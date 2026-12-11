#lang racket/base

;; asm 标准扩展：A 原子、Zicsr、effects 校验、fixed-reg 约束。
;;
;; 向量不在本测试范围内：它需要单独的寄存器类和状态模型。

(require rackunit
         racket/list
         "../syntax/api.rkt"
         "../common/api.rkt"
         "../driver/expand-program.rkt"
         "../driver/analyze-program.rkt"
         "../driver/image.rkt"
         "../vasm/api.rkt"
         "../backend/api.rkt")

;; ---------------------------------------------------------------------------
;; vasm 指令效果标签

(define-values (amo-reads amo-writes amo-tags)
  (vasm-instr-effects '(amoadd.d.aqrl a b a)))
(check-equal? (sort amo-reads symbol<?) '(a b))
(check-equal? amo-writes '(a))
(check-equal? amo-tags '(:memory-read :memory-write))

(define-values (_csrr-reads _csrr-writes csrr-tags)
  (vasm-instr-effects '(csrr a mscratch)))
(check-equal? csrr-tags '(:csr-read))

(define-values (_csrw-reads _csrw-writes csrw-tags)
  (vasm-instr-effects '(csrw t mscratch)))
(check-equal? csrw-tags '(:csr-read :csr-write))

(define-values (_ld-reads _ld-writes ld-tags)
  (vasm-instr-effects '(load 8 a b 0)))
(check-equal? ld-tags '(:memory-read))

(define-values (_st-reads _st-writes st-tags)
  (vasm-instr-effects '(store 8 a 0 b)))
(check-equal? st-tags '(:memory-write))

(define-values (_lr-reads _lr-writes lr-tags)
  (vasm-instr-effects '(lr.d.aq a b)))
(check-equal? lr-tags '(:memory-read))

(define-values (_sc-reads _sc-writes sc-tags)
  (vasm-instr-effects '(sc.d.rl a b c)))
(check-equal? sc-tags '(:memory-write))

(define-values (_f-reads _f-writes f-tags)
  (vasm-instr-effects '(fence)))
(check-equal? f-tags '(:memory-read :memory-write))

(define-values (_e-reads _e-writes e-tags)
  (vasm-instr-effects '(ecall)))
(check-equal? e-tags '(:trap))

;; ---------------------------------------------------------------------------
;; validate-asm-block：effects 与 fixed-reg

(define s64 (int-type-by-name 's64))
(define regular-binds
  (list (list 'a 'inout #f s64)
        (list 'b 'in #f ptr-type)
        (list 't 'temp #f s64)))
(define temp-binds (list (list 't 'temp #f s64)))

(define (validate binds effects instrs)
  (validate-asm-block binds effects instrs
                      #:effects vasm-instr-effects
                      #:physical-register? vasm-physical-register?
                      #:normalize-preg normalize-physical-register))

(define (check-bad thunk)
  (check-exn exn:fail? thunk))

;; AMO 必须声明 :memory（或 read/write）。
(check-bad (lambda () (validate regular-binds '() '((amoadd.d.aqrl a b a)))))
(check-true (vblock? (validate regular-binds '(:memory) '((amoadd.d.aqrl a b a)))))

;; CSR 必须声明 :csr（或对应 read/write）。
(check-bad (lambda ()
             (validate regular-binds '()
                       '((li t 0) (csrw t mscratch)))))
(check-true (vblock? (validate regular-binds '(:csr)
                               '((li t 0) (csrw t mscratch) (csrr a mscratch)))))

;; trap 必须显式声明。
(check-bad (lambda () (validate temp-binds '() '((ecall)))))
(check-true (vblock? (validate temp-binds '(:trap) '((ecall)))))

;; 直线块禁止压缩控制流。
(check-bad (lambda () (validate temp-binds '() '((c.j foo)))))

;; vreg 名不能与物理寄存器同名。
(check-bad (lambda ()
             (validate (list (list 't0 'temp #f s64)) '()
                       '((li t0 1)))))
(check-bad (lambda ()
             (validate (list (list 's10 'temp #f s64)) '()
                       '((li s10 1)))))

;; 指令里不能直接使用物理寄存器；必须经 vreg + fixed-reg。
(check-bad (lambda () (validate temp-binds '() '((add t t0 x0)))))
(check-bad (lambda () (validate temp-binds '() '((add t s10 x0)))))
(check-true (vblock? (validate temp-binds '()
                               '((fixed-reg t s10) (add t t x0)))))

;; fixed-reg 只能是普通 GPR，且不能占 x0/ra/sp。
(check-bad (lambda () (validate temp-binds '() '((fixed-reg t sp) (li t 1)))))
(check-bad (lambda () (validate temp-binds '() '((fixed-reg t ra) (li t 1)))))
(check-bad (lambda () (validate temp-binds '() '((fixed-reg t x0) (li t 1)))))
(check-bad (lambda () (validate temp-binds '() '((fixed-reg t v0) (li t 1)))))
(check-true (vblock? (validate temp-binds '() '((fixed-reg t s10) (li t 1)))))

;; ---------------------------------------------------------------------------
;; 完整流水线：解析新 effects、lower、vasm、编码、发射

(define src
  "(module rt rt
     (provide underflow)
     (define-fun underflow () void (return)))
   (module m rt
     (require rt)
     (bind-rt-entry main)
     (define-var (s64 g) 0)
     (define-fun main () void
       (define-var (ptr p) (get-addr g))
       (asm (bind ((out g a) (temp t (s64))))
            (effects :csr)
            (li t 0)
            (csrw t mscratch)
            (csrr a mscratch))
       (asm (bind ((inout g a) (in p b)))
            (effects :memory)
            (amoadd.d.aqrl a b a))
       (return))
     (provide main g))
   (module l layout
     (region text (base #x80000000) (size #x1000) (align 4096) (flags r x))
     (region rodata (base #x80001000) (size #x1000) (align 4096) (flags r))
     (region data (base #x80002000) (size #x10000) (align 4096) (flags r w))
     (region bss (base #x80012000) (size #x1000) (align 4096) (flags r w))
     (entry (m main)))")

(define r (compile-image (analyze-program (expand-program (read-syntax-string src)))))
(check-true (bytes? (image-result-image r)))
(check-true (> (bytes-length (image-result-image r)) 0))

(printf "rt-asm-ext-test: ok\n")
