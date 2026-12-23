#lang racket/base

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/vector
         "../../backend/rt/ir.rkt"
         "../../backend/rt/optimize.rkt")

(define (single-fn f)
  (vector-ref (lir-program-functions
               (optimize-program (lir-program 'f (vector f) #())))
              0))

;; pure constant folding + propagation into return
(define folded
  (single-fn
   (lir-function
    'f 0 's64 3
    (vector
     (lir-block 'entry
                (vector
                 (lir-const (vreg 0) 10)
                 (lir-const (vreg 1) 32)
                 (lir-binop '+ 's64 (vreg 2) (vreg 0) (vreg 1)))
                (lir-ret (vreg 2)))))))
(define folded-block (vector-ref (lir-function-blocks folded) 0))
(check-equal? (vector-length (lir-block-instrs folded-block)) 0)
(define folded-ret (lir-block-term folded-block))
(check-true (lir-ret? folded-ret))
(check-true (imm? (lir-ret-value folded-ret)))
(check-equal? (imm-value (lir-ret-value folded-ret)) 42)

;; narrow wrapping semantics match emit: s8 127+1 -> -128, b8 255+1 -> 0
(define (fold-binop-result type op a b)
  (define fn
    (lir-function
     'f 0 's64 3
     (vector
      (lir-block 'entry
                 (vector
                  (lir-const (vreg 0) a)
                  (lir-const (vreg 1) b)
                  (lir-binop op type (vreg 2) (vreg 0) (vreg 1)))
                 (lir-ret (vreg 2))))))
  (define opt (single-fn fn))
  (define ret (lir-block-term (vector-ref (lir-function-blocks opt) 0)))
  (imm-value (lir-ret-value ret)))

(check-equal? (fold-binop-result 's8 '+ 127 1) -128)
(check-equal? (fold-binop-result 'b8 '+ 255 1) 0)
(check-equal? (fold-binop-result 'b8 'shl 1 7) 128)
(check-equal? (fold-binop-result 'b8 'shr 128 1) 64)
(check-equal? (fold-binop-result 'b8 '/ 255 2) 127)
(check-equal? (fold-binop-result 's8 '/ -7 2) -3)

;; constant branch -> jump, unreachable block pruned
(define branched
  (single-fn
   (lir-function
    'f 0 's64 3
    (vector
     (lir-block 'entry
                (vector (lir-const (vreg 0) 0))
                (lir-branch 'bne (vreg 0) (imm 0) 'then 'else))
     (lir-block 'then
                (vector (lir-const (vreg 1) 1))
                (lir-ret (vreg 1)))
     (lir-block 'else
                (vector (lir-const (vreg 2) 2))
                (lir-ret (vreg 2)))))))
(define branched-blocks (lir-function-blocks branched))
(check-equal? (vector-length branched-blocks) 2)
(check-equal? (map lir-block-label (vector->list branched-blocks))
              '(entry else))
(check-true (lir-jump? (lir-block-term (vector-ref branched-blocks 0))))
(check-equal? (lir-jump-target (lir-block-term (vector-ref branched-blocks 0)))
              'else)
(define else-ret (lir-block-term (vector-ref branched-blocks 1)))
(check-true (imm? (lir-ret-value else-ret)))
(check-equal? (imm-value (lir-ret-value else-ret)) 2)

;; call is an optimization barrier: constants are not propagated across it
(define barrier-fn
  (single-fn
   (lir-function
    'f 0 's64 3
    (vector
     (lir-block 'entry
                (vector
                 (lir-const (vreg 0) 1)
                 (lir-call (vreg 1) 'callee #())
                 (lir-binop '+ 's64 (vreg 2) (vreg 0) (vreg 0)))
                (lir-ret (vreg 2)))))))
(define barrier-instrs (lir-block-instrs (vector-ref (lir-function-blocks barrier-fn) 0)))
(check-true (ormap lir-call? (vector->list barrier-instrs)))
(check-true (ormap lir-binop? (vector->list barrier-instrs)))
(check-true (ormap lir-const? (vector->list barrier-instrs)))

;; barrier operand propagation: constant reaches call argument before alias reset
(define barrier-prop-fn
  (single-fn
   (lir-function
    'f 0 's64 2
    (vector
     (lir-block 'entry
                (vector
                 (lir-const (vreg 0) 1)
                 (lir-call #f 'callee (vector (vreg 0))))
                (lir-ret (imm 0)))))))
(define barrier-prop-call
  (for/first ([inst (in-vector
                     (lir-block-instrs
                      (vector-ref (lir-function-blocks barrier-prop-fn) 0)))]
              #:when (lir-call? inst))
    inst))
(check-not-false barrier-prop-call)
(define barrier-prop-arg
  (vector-ref (lir-call-args barrier-prop-call) 0))
(check-true (imm? barrier-prop-arg))
(check-equal? (imm-value barrier-prop-arg) 1)

;; dead pure definition removal
(define dce-fn
  (single-fn
   (lir-function
    'f 1 's64 2
    (vector
     (lir-block 'entry
                (vector
                 (lir-param (vreg 0) 0)
                 (lir-binop '+ 's64 (vreg 1) (vreg 0) (vreg 0)))
                (lir-ret (vreg 0)))))))
(define dce-instrs (vector->list (lir-block-instrs (vector-ref (lir-function-blocks dce-fn) 0))))
(check-false (ormap lir-binop? dce-instrs))
(check-true (ormap lir-param? dce-instrs))

(printf "tests/backend/optimizer: ok\n")
