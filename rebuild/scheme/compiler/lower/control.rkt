#lang racket/base

;; Control primitive lowering facade.
;;
;; Arity/diagnostic validation stays here in the scheme compiler; all state
;; machine lowering lives in `scheme/state/compiler/control-lower.rkt`.

(provide lower-control-prim!
         lower-continuation-dispatch!)

(require "../../state/compiler/control-lower.rkt"
         "../errors.rkt")

(define (check-arity! name n src expected)
  (unless (= n expected)
    (scheme-fail 'scheme-lower
                 (format "~a expects ~a arguments" name expected)
                 name src)))

(define (check-range! name n src lo hi)
  (unless (and (>= n lo) (<= n hi))
    (scheme-fail 'scheme-lower
                 (if (= (add1 lo) hi)
                     (format "~a expects ~a or ~a arguments" name lo hi)
                     (format "~a expects ~a to ~a arguments" name lo hi))
                 name src)))

(define (lower-control-prim! st name arg-slots src)
  (define n (length arg-slots))
  (case name
    [(make-continuation-prompt-tag default-continuation-prompt-tag)
     (check-arity! name n src 0)]
    [(continuation-prompt-available?)
     (check-arity! name n src 1)]
    [(call-with-escape-continuation call/ec)
     (check-arity! name n src 1)]
    [(call-with-continuation-prompt)
     (check-range! name n src 1 3)]
    [(abort-current-continuation)
     (check-range! name n src 1 2)]
    [(call-with-composable-continuation)
     (check-range! name n src 1 2)]
    [(call-with-current-continuation call/cc)
     (check-range! name n src 1 2)]
    [(%with-continuation-mark)
     (check-arity! name n src 3)]
    [(continuation-mark-set-first)
     (check-arity! name n src 2)]
    [(dynamic-wind)
     (check-arity! name n src 3)]
    [else
     (scheme-fail 'scheme-lower
                  (format "internal: not a control primitive: ~a" name)
                  name src)])
  (state-lower-control-prim! st name arg-slots))

(define (lower-continuation-dispatch! st rator-slot arg-slots result-slot
                                      cont-resume-block merge-label src)
  (state-lower-continuation-dispatch!
   st rator-slot arg-slots result-slot cont-resume-block merge-label))
