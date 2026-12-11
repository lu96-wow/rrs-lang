#lang racket/base
(require rackunit racket/list "../frontend/api.rkt" "../typecheck/api.rkt" "../liveness/api.rkt" "../regalloc/api.rkt" "../layout/api.rkt" "../backend/api.rkt" "../lang/rt/api.rkt" "../lang/asm/api.rkt" "../core/api.rkt" "../types/api.rkt" "../common/api.rkt" "../asm-region/api.rkt")






(define s64 's64)
(define ptr 'ptr)

(define (phys? x)
  (and (symbol? x)
       (regexp-match? #rx"^(x[0-9]+|s[0-9]+|t[0-9]+|a[0-9]+|sp|ra|zero)$"
                      (symbol->string x))))

(define (normalize x) x)

(define (bind name mode #:source [source #f])
  (ar-bind name mode source s64))

(define (fixed name preg) (ar-fixed name preg))

(define (region id binds fixed* effects instrs)
  (ar-region id binds fixed* effects
             (for/list ([i (in-list instrs)]) (asm-instr i #f))
             #f))

(define (run r #:available [available '(x5 x6 x7 x10 x18 x19 x20 x21 x22 x28)]
             #:effects [effect-fn default-effect-tags])
  (elaborate-region r
                    #:effects effect-fn
                    #:physical-register? phys?
                    #:normalize-preg normalize
                    #:available available))

;; ---------------------------------------------------------------------------
;; region 局部性

;; 两个不相交 region 可以各自 fixed 到同一个物理寄存器。
(define r1
  (region 'r1
          (list (bind 't 'temp))
          (list (fixed 't 'x26))
          '()
          '((li t 1))))
(define r2
  (region 'r2
          (list (bind 't 'temp))
          (list (fixed 't 'x26))
          '()
          '((li t 2))))
(define a1 (run r1))
(define a2 (run r2))
(check-equal? (hash-ref (ar-allocation-colors a1) 't) 'x26)
(check-equal? (hash-ref (ar-allocation-colors a2) 't) 'x26)

;; fixed-reg 默认 live 到 region 结束，所以同一 region 内其它 vreg
;; 不能复用这个物理寄存器；但另一个 region 可以重新 fixed 到同一个寄存器。
(define r3
  (region 'r3
          (list (bind 't 'temp) (bind 'u 'temp))
          (list (fixed 't 'x26))
          '()
          '((li t 1) (li u 2))))
(define a3 (run r3 #:available '(x26 x5)))
(check-equal? (hash-ref (ar-allocation-colors a3) 't) 'x26)
(check-equal? (hash-ref (ar-allocation-colors a3) 'u) 'x5)

;; out/inout 在 region 末尾 live；物理 clobber 只影响重叠的 live vreg。
;; 这里直接构造 checked region，模拟后端给出的隐式 clobber（like ecall a0-a7）。
(define cr4
  (ar-checked-region
   'r4
   (list (ar-bind 'u 'out 'slot-u s64))
   '()
   '()
   (list (ar-instr '(li u 1) '() '(u) '() #f)
         (ar-instr '(clobber u) '(u) '(x10) '() #f))
   '(u)))
(define lv4 (region-liveness cr4 #:physical-register? phys? #:normalize-preg normalize))
(define a4 (allocate-region cr4 lv4 #:available '(x10 x5) #:normalize-preg normalize))
(check-equal? (hash-ref (ar-allocation-colors a4) 'u) 'x5)

;; 指令里的原始物理寄存器拒绝（模拟显式读 x10）。
(define (phys-read-effect _i)
  (values '(x10) '() '()))
(check-exn exn:fail?
           (lambda ()
             (run (region 'bad1
                          (list (bind 't 'temp))
                          '()
                          '()
                          '((clobber-phys t x10)))
                  #:effects phys-read-effect)))

;; vreg 名与物理寄存器同名拒绝。
(check-exn exn:fail?
           (lambda ()
             (run (region 'bad2
                          (list (bind 'x10 'temp))
                          '()
                          '()
                          '((li x10 1))))))

;; fixed 目标必须是 GPR，且 x0/ra/sp 保留。
(for ([p '(x0 x1 x2 sp ra)])
  (check-exn exn:fail?
             (lambda ()
               (run (region 'bad-fixed
                            (list (bind 't 'temp))
                            (list (fixed 't p))
                            '()
                            '((li t 1)))))))

;; effects 必须覆盖实际效果。
(define (amo-effect _i)
  (values '() '() '(:memory-read :memory-write)))
(check-exn exn:fail?
           (lambda ()
             (run (region 'bad-effects
                          (list (bind 't 'temp))
                          '()
                          '()
                          '((amo-unknown t x5 x6)))
                  #:effects amo-effect)))

(printf "asm-region-test: ok\n")
