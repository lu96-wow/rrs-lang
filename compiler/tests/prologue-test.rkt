#lang racket/base
(require rackunit
         racket/list
         "../driver/api.rkt"
         "../backend/api.rkt"
         "../core/api.rkt"
         "../types/api.rkt"
         "../common/api.rkt")

;; Regression: clobber spill can insert i-spill as the first BIR instruction
;; (alloc-zero starts with a call).  The parameter prologue must still load
;; parameters whose entry home is a register; otherwise the callee uses the
;; caller's stale scratch value on the second call.

(define r
  (program-compilation-result
   (compile-program-files (list "examples/rt/runtime-base.rt"))))
(define mm (image-result-machine r))
(define mcs (machine-module-codes mm))
(define by-sym
  (for/hash ([mc (in-list mcs)])
    (values (bir-code-sym (machine-code-code mc)) (machine-code-code mc))))
(define by-global
  (for/hash ([g (in-list (machine-module-globals mm))])
    (values (bir-global-label g) (bir-global-type g))))
(define desc-of
  (for/hash ([mc (in-list mcs)])
    (values (bir-code-sym (machine-code-code mc))
            (append (bir-code-label (machine-code-code mc)) '(desc)))))

(define mc
  (for/first ([mc (in-list mcs)]
              #:when (eq? 'alloc-zero
                          (key-name (bir-code-sym (machine-code-code mc)))))
    mc))
(define c (machine-code-code mc))
(define alloc (machine-code-slot-alloc mc))
(define-values (native _marks)
  (emit-bir-code mc by-global by-sym desc-of #f #f))

(define n-slot (car (bir-code-params c)))
(define n-home (hash-ref (slot-allocation-regs alloc) n-slot #f))
(check-true (symbol? n-home))
(check-equal? (car native)
              (list 'ld n-home 's11 (slot-off n-slot)))

(printf "prologue-test: ok, n ~a <- s11+~a\n" n-home (slot-off n-slot))
