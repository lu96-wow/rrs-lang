#lang racket/base
(require rackunit racket/list "../frontend/api.rkt" "../typecheck/api.rkt" "../regalloc/api.rkt" "../layout/api.rkt" "../lang/rt/api.rkt" "../lang/asm/api.rkt" "../common/api.rkt" "../types/api.rkt" "../driver/api.rkt" "../core/api.rkt" "../asm-region/api.rkt" "../backend/api.rkt"
         "../mir/api.rkt")






(define src
  "(module m rt
     (struct Point ((x s64) (y s64)))
     (define-var ((array s64 4) buf))
     (define-var (s64 g) 0)
     (define-fun f (((ptr Point) p)) s64
       (set! (field-ref (deref p) x) 1)
       (set! (index-ref buf 0) 2)
       (return (+ (field-ref (deref p) x) (load s64 (get-addr buf) 0))))
     (define-fun id ((s64 x)) s64 (return x))
     (define-fun use () s64
       (define-var ((lambda-ptr id) fp) (lambda-ptr id))
       (return (lambda-ptr-call fp (truncate s64 1))))
     (provide f id use buf g))")

(define pa (analyze-program (expand-rt-program (read-syntax-string src))))
(define checked (hash-ref (program-analysis-checked pa) 'm))
(define bm (verify-module (lower-module checked)))
(define asm-prep
  (prepare-asm-regions bm
                       #:effects vasm-instr-effects
                       #:physical-register? vasm-physical-register?
                       #:normalize-preg normalize-physical-register))
(define mir0 (select-module bm #:asm-prep asm-prep))
(verify-mir-module mir0)
(define mir1 (allocate-mir-module (expand-mir-abi (insert-barrier-saves-module mir0))))
(verify-mir-module mir1 #:final? #t)
(check-equal? (length (mir-module-codes mir1)) 3)

(printf "rt-forms-test: ok\n")
