#lang racket/base

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/vector
         "../../backend/rt/ir.rkt"
         "../../backend/rt/optimize.rkt"
         "../../backend/rt/verify.rkt")

;; constant folding + branch fold + unreachable prune
(define fn-fold
  (lir-function
   'f 0 's64 4 #() #f
   (vector
    (lir-block
     'entry
     (vector
      (lir-const (lir-vreg 0) 6 #f)
      (lir-const (lir-vreg 1) 7 #f)
      (lir-binop '* 's64 (lir-vreg 2) (lir-vreg 0) (lir-vreg 1) #f)
      (lir-const (lir-vreg 3) 0 #f))
     (term-branch 'bne (lir-imm 1) (lir-imm 0) 'taken 'dead #f))
    (lir-block 'taken (vector) (term-ret (lir-vreg 2) #f))
    (lir-block 'dead (vector) (term-ret (lir-imm 0) #f))) #f))

(define prog-fold (lir-program 'f (vector fn-fold) #()))
(define opt (optimize-lir-program prog-fold))
(define f-opt (vector-ref (lir-program-functions opt) 0))
(check-equal? (vector-length (lir-function-blocks f-opt)) 2)
(define entry-opt (vector-ref (lir-function-blocks f-opt) 0))
(check-true (term-jump? (lir-block-term entry-opt)))
(check-equal? (term-jump-target (lir-block-term entry-opt)) 'taken)
(check-true (for/or ([inst (in-vector (lir-block-instrs entry-opt))])
              (and (lir-const? inst)
                   (= (lir-const-value inst) 42))))
(define-values (verified diags) (verify-lir-program opt))
(check-not-false verified)
(check-equal? diags '())

;; division by zero must not fold
(define fn-div
  (lir-function
   'd 0 's64 2 #() #f
   (vector
    (lir-block
     'entry
     (vector
      (lir-const (lir-vreg 0) 1 #f)
      (lir-binop '/ 's64 (lir-vreg 1) (lir-vreg 0) (lir-imm 0) #f))
     (term-ret (lir-vreg 1) #f))) #f))
(define opt-div (optimize-lir-program (lir-program 'd (vector fn-div) #())))
(define d-entry (vector-ref (lir-function-blocks
                             (vector-ref (lir-program-functions opt-div) 0)) 0))
(check-true (for/or ([inst (in-vector (lir-block-instrs d-entry))])
              (lir-binop? inst)))

;; narrow signed/unsigned shift and cast folding
(define fn-shift
  (lir-function
   's 0 's64 3 #() #f
   (vector
    (lir-block
     'entry
     (vector
      (lir-const (lir-vreg 0) 255 #f)
      (lir-cast 'truncate 's64 'b8 (lir-vreg 1) (lir-vreg 0) #f)
      (lir-const (lir-vreg 2) 0 #f))
     (term-ret (lir-vreg 1) #f))) #f))
(define opt-shift (optimize-lir-program (lir-program 's (vector fn-shift) #())))
(define s-entry (vector-ref (lir-function-blocks
                             (vector-ref (lir-program-functions opt-shift) 0)) 0))
(check-true (for/or ([inst (in-vector (lir-block-instrs s-entry))])
              (and (lir-const? inst)
                   (= (lir-const-value inst) 255))))
;; dead pure defs (the source const and the unused trailing const) are removed
(check-equal? (vector-length (lir-block-instrs s-entry)) 1)

(printf "tests/backend/rt-lir-optimize: ok\n")
