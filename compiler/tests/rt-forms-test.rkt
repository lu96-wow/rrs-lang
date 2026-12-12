#lang racket/base
(require rackunit racket/list "../frontend/api.rkt" "../typecheck/api.rkt" "../liveness/api.rkt" "../regalloc/api.rkt" "../layout/api.rkt" "../lang/rt/api.rkt" "../lang/asm/api.rkt" "../common/api.rkt" "../types/api.rkt" "../driver/api.rkt" "../core/api.rkt" "../asm-region/api.rkt" "../backend/api.rkt")






(define src
  "(module m rt
     (struct Point ((x s64) (y s64)))
     (define-var ((array s64 4) buf))
     (define-var (s64 g) 0)
     (define-fun f ((ptr p)) s64
       (set! (field-ref p Point x) 1)
       (set! (index-ref (get-addr buf) (array s64 4) 0) 2)
       (return (+ (field-ref p Point x) (load s64 (get-addr buf) 0))))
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
(define allocated (assign-slot-registers bm #:asm asm-prep))
(define native (finish-asm-regions allocated asm-prep
                                   #:native vasm-instr->native
                                   #:spill-load asm-spill-load
                                   #:spill-store asm-spill-store
                                   #:normalize-preg normalize-physical-register))
(for-each bir-check! (bir-module-codes native))

(check-equal? (length (bir-module-codes native)) 3)

(printf "rt-forms-test: ok\n")
