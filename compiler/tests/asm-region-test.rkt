#lang racket/base
(require rackunit
         racket/list
         "../common/api.rkt"
         "../core/api.rkt"
         "../asm-region/api.rkt"
         "../types/api.rkt")

;; asm-region 的校验边界：bind / fixed / effects / 物理寄存器 / 直线控制流。
;; 分配行为由 asm-unified-test 覆盖。

(define s64 's64)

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

(define (validate r #:effects [effect-fn default-effect-tags])
  (validate-region r
                   #:effects effect-fn
                   #:physical-register? phys?
                   #:normalize-preg normalize))

(define (bad r #:effects [effect-fn default-effect-tags])
  (check-exn exn:fail? (lambda () (validate r #:effects effect-fn))))

;; 合法 region
(check-true
 (ar-checked-region?
  (validate (region 'ok
                    (list (bind 't 'temp))
                    (list (fixed 't 'x5))
                    '()
                    '((li t 1))))))

;; vreg 名不能与物理寄存器同名。
(bad (region 'bad-name
             (list (bind 'x10 'temp))
             '()
             '()
             '((li x10 1))))

;; 指令里不能直接读物理寄存器。
(define (phys-read-effect _i) (values '(x10) '() '()))
(bad (region 'bad-phys
             (list (bind 't 'temp))
             '()
             '()
             '((clobber-phys t x10)))
     #:effects phys-read-effect)

;; fixed 必须是 GPR，且 x0/ra/sp 保留。
(for ([p '(x0 x1 x2 sp ra)])
  (bad (region 'bad-fixed
               (list (bind 't 'temp))
               (list (fixed 't p))
               '()
               '((li t 1)))))

;; 两个 vreg 不能钉到同一 preg。
(bad (region 'bad-fixed-dup
             (list (bind 't 'temp) (bind 'u 'temp))
             (list (fixed 't 'x5) (fixed 'u 'x5))
             '()
             '((li t 1) (li u 1))))

;; read-before-def。
(bad (region 'bad-read
             (list (bind 't 'temp) (bind 'u 'temp))
             '()
             '()
             '((add t u t))))

;; out 必须在 region 内写入。
(bad (region 'bad-out
             (list (bind 'o 'out #:source 'slot-o))
             '()
             '()
             '((li t 1))))

;; 直线块禁止控制转移。
(bad (region 'bad-branch
             (list (bind 't 'temp))
             '()
             '()
             '((j somewhere))))

;; effects 必须覆盖指令实际效果。
(define (mem-effect _i) (values '() '() '(:memory-read)))
(bad (region 'bad-effects
             (list (bind 't 'temp))
             '()
             '()
             '((load 8 t x0 0)))
     #:effects mem-effect)

(printf "asm-region-test: ok\n")
