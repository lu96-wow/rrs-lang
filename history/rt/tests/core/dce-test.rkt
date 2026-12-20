#lang racket/base

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../compiler/backend/api.rkt")

(define b32 '(bnum 32 #t))
(define (v i) (core-v i))
(define (s i) (core-s i))
(define (im n) (core-i n))
(define (ins op src . args) (apply core-instr op src args))
(define (blk label instrs term) (make-core-block label instrs term #f))

(define (make-fun instrs)
  (make-core-fun 'f 'f '() b32
                 (list (make-core-vreg 0 b32 'local "v0" #f)
                       (make-core-vreg 1 b32 'local "v1" #f)
                       (make-core-vreg 2 b32 'local "v2" #f))
                 (list (make-core-slot 0 b32 'local "x"))
                 'entry
                 (list (blk 'entry instrs (ins 'ret #f (v 2))))
                 #f))

;; A dead pure chain: v0 -> v1 -> v2, but only v2 is returned.
(define chain-fun
  (make-fun
   (list (ins 'const #f (v 0) (im 7))
         (ins 'binop #f 'add (v 1) (v 0) (im 1))
         (ins 'const #f (v 2) (im 42)))))
(define chain-cfg (build-cfg chain-fun))
(define chain-live (liveness chain-fun chain-cfg))
(check-equal? (verify-live-info chain-fun chain-cfg chain-live) '())
;; only the last dead def is visible before DCE; iteration removes the chain
(check-equal? (live-info-dead-pure chain-live) '(1))
(define reduced (eliminate-dead-pure chain-fun))
(define reduced-ops (map core-instr-op (core-fun-instrs reduced)))
(check-equal? reduced-ops '(const ret))
(check-equal? (core-instr-args (car (core-fun-instrs reduced)))
              (list (v 2) (im 42)))

;; Side-effecting/memory ops are retained even when their result is unused.
(define eff-fun
  (make-fun
   (list (ins 'load #f b32 (v 0) (s 0) (im 0))
         (ins 'store #f b32 (s 0) (im 0) (im 9))
         (ins 'call #f (v 1) (core-c 'callee) 'ret0)
         (ins 'const #f (v 2) (im 1)))))
(define eff-reduced (eliminate-dead-pure eff-fun))
(check-equal? (map core-instr-op (core-fun-instrs eff-reduced))
              '(load store call const ret))

;; Pipeline runs DCE before liveness/RA and never emits the dead chain.
(define backend (run-backend chain-fun))
(check-equal? (cadr (assq 'diagnostics (cdr backend))) '())
(define final (cadr (assq 'final (cdr backend))))
(check-equal? (map core-instr-op (core-fun-instrs final)) '(const ret))
(check-equal? (core-instr-args (car (core-fun-instrs final))) (list (core-p 'x8) (im 42)))

(printf "tests/core/dce: ok\n")
