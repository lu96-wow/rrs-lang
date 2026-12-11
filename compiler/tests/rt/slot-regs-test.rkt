#lang racket/base

;; BIR 槽 home 寄存器 + asm in/out coalescing。

(require rackunit
         racket/list
         "../../rt/api.rkt"
         "../../bir/api.rkt"
         "../../vasm/api.rkt"
         "../../backend/effects.rkt"
         "../../syntax/api.rkt")

(define (pipeline src)
  (define m (parse-rt-program (stx->datum (car (read-syntax-string src)))))
  (define b (lower-module (typecheck-module m)))
  (assign-slot-registers b))

(define b (pipeline "(module m rt
  (define-fun f ((s64 x)) s64
    (let (((s64 y) 65))
      (asm (bind ((inout y a)
                  (temp t (s64))))
           (effects)
           (li t 1)
           (add a a t))
      (return y))))"))

(define c (car (bir-module-codes b)))
(define regs (bir-code-regs c))
(check-true (hash? regs))

(define yslot
  (findf (lambda (s) (eq? (slot-name s) 'y))
         (frame-layout-slots (bir-code-layout c))))
(check-not-false yslot)
(check-equal? (hash-ref regs yslot) 'x8)

;; vasm 把 inout vreg 固定到同一个 home 寄存器，elaborate 后 bind 里就是 x8。
(define b2 (elaborate-vasm b
                           #:effects vasm-instr-effects
                           #:native vasm-instr->native
                           #:normalize-preg normalize-physical-register))
(define c2 (car (bir-module-codes b2)))
(define asm (findf i-asm? (bir-code-instrs c2)))
(check-not-false asm)
(define bind (findf (lambda (b) (eq? (cadr b) 'inout)) (i-asm-bind asm)))
(check-not-false bind)
(check-equal? (car bind) 'x8)
(check-equal? (caddr bind) yslot)

;; 直接使用 s0/s1 的 asm 不参与提升。
(define b3 (pipeline "(module m rt
  (define-fun f ((s64 x)) s64
    (let (((s64 y) 65))
      (asm (bind ((out y a)))
           (effects)
           (move a s0))
      (return y))))"))
(define regs3 (bir-code-regs (car (bir-module-codes b3))))
(check-true (hash? regs3))
(check-false (member 'x8 (hash-values regs3)))   ; asm 直接用了 s0，x8 不再作为 home

;; `in` 只读，不能和 home 共用寄存器：asm 可以写 vreg，但不能破坏 rt 槽。
(let* ([b4 (pipeline "(module m rt
  (define-fun f ((s64 x)) s64
    (let (((s64 y) 65))
      (asm (bind ((in y a)))
           (effects)
           (add a a x))
      (return y))))")]
       [c4 (car (bir-module-codes b4))]
       [regs4 (bir-code-regs c4)]
       [ys (findf (lambda (s) (eq? (slot-name s) 'y))
                  (frame-layout-slots (bir-code-layout c4)))]
       [home (and regs4 (hash-ref regs4 ys #f))]
       [b4e (elaborate-vasm b4
                            #:effects vasm-instr-effects
                            #:native vasm-instr->native
                            #:normalize-preg normalize-physical-register)]
       [asm4 (findf i-asm? (bir-code-instrs (car (bir-module-codes b4e))))]
       [inbind (findf (lambda (b) (eq? (cadr b) 'in)) (i-asm-bind asm4))])
  (check-true (symbol? home))
  (check-not-false inbind)
  (check-false (equal? (car inbind) home)))

;; 全函数 RA：非 asm 的标量槽也分配；跨 call 的已分配槽插入 spill/reload。
(define bc (pipeline "(module m rt
  (define-fun g ((s64 z)) s64 (return z))
  (define-fun f ((s64 x)) s64
    (let (((s64 y) 5))
      (g 1)
      (return (+ y x)))))"))
(define fc (findf (lambda (c) (eq? (key-name (bir-code-sym c)) 'f))
                  (bir-module-codes bc)))
(check-true (hash? (bir-code-regs fc)))
(check-true (ormap i-call? (bir-code-instrs fc)))
(check-true (ormap i-spill? (bir-code-instrs fc)))
(check-true (ormap i-reload? (bir-code-instrs fc)))

(printf "slot-regs-test: ok\n")
