#lang racket/base

;; Tailcall emission: in-place rebuild vs overlap fallback, stack check.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../core/api.rkt")

(define b32 '(bnum 32 #t))
(define (s i) (core-s i))
(define (im n) (core-i n))
(define (ins op src . args) (apply core-instr op src args))
(define (blk label instrs term) (make-core-block label instrs term #f))
(define (has? x xs) (and (member x xs) #t))

(define (param-fun label params slots term)
  (make-core-fun label label params b32 '() slots 'entry
                 (list (blk 'entry '() term)) #f))

;; In-place tailcall: immediate arg, target param slot does not overlap source.
(define callee0
  (param-fun 'callee
             (list (make-core-param 0 b32 "x"))
             (list (make-core-slot 0 b32 'param "x"))
             (ins 'ret #f (im 0))))
(define main0
  (param-fun 'main '() '()
             (ins 'tailcall #f (core-c 'callee) (im 7))))
(define mod0 (make-core-module 'm '() (list main0 callee0)))
(define frame0 (frame-module mod0))
(define items0 (asm-items (emit-module mod0 frame0)))
(check-true (has? (asm-label '(main tail-overflow 0)) items0))
(check-true
 (ormap (lambda (i)
          (and (asm-insn? i)
               (eq? (asm-insn-mnemonic i) 'bltu)
               (equal? (list-ref (asm-insn-operands i) 0) 'x24)))
        items0))
(check-true (has? (asm-insn 'sd 'x0 'x27 8) items0))
(check-true (has? (asm-insn 'j (asm-sym 'callee)) items0))
;; in-place path must not need a synthetic normal-call return label
(check-false (has? (asm-label '(main (tailret 0))) items0))

;; Swapped parameter slots overlap in-place copies: fall back to call + return.
(define callee2
  (param-fun 'callee
             (list (make-core-param 0 b32 "a")
                   (make-core-param 1 b32 "b"))
             (list (make-core-slot 0 b32 'param "a")
                   (make-core-slot 1 b32 'param "b"))
             (ins 'ret #f (im 0))))
(define main2
  (param-fun 'main
             (list (make-core-param 0 b32 "a")
                   (make-core-param 1 b32 "b"))
             (list (make-core-slot 0 b32 'param "a")
                   (make-core-slot 1 b32 'param "b"))
             (ins 'tailcall #f (core-c 'callee) (s 1) (s 0))))
(define mod2 (make-core-module 'm '() (list main2 callee2)))
(define frame2 (frame-module mod2))
(define items2 (asm-items (emit-module mod2 frame2)))
(check-true (has? (asm-label '(main (tailret 0))) items2))
(check-true (has? (asm-insn 'jalr 'x0 'x30 0) items2))
(check-false (has? (asm-label '(main tail-overflow 0)) items2))

(printf "tests/core/tailcall: ok\n")
