#lang racket/base

;; tests/legacy/phase-test.rkt — assert the phase products as s-expressions.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         "../../common/api.rkt"
         "../../spec/legacy/binding.rkt"
         "../../spec/legacy/interface.rkt"
         "../../common/diagnostic.rkt"
         "../../spec/phase/phase.rkt"
         "../../spec/phase/example.rkt")

;; ---------------------------------------------------------------------------
;; one begin-for-syntax form = one phase body = one letrec plan

(check-equal? (phase-body->datum p1-phase-body)
              `(phase-body 1
                 ((def-req 1 value f ,(scope-set-ids p1-base) 1 source)
                  (def-req 1 value g ,(scope-set-ids p1-base) 1 source))))

(check-equal? (phase-plan->datum p1-phase-plan)
              '(phase-plan 1
                 ((module-ref p1 1 f) (module-ref p1 1 g))
                 ((module-ref p1 1 f) (module-ref p1 1 g))))

;; every slot exists before evaluation: definitions = eval-order, both complete
(check-equal? (length (phase-plan-definitions p1-phase-plan)) 2)
(check-equal? (length (phase-plan-eval-order p1-phase-plan)) 2)

;; ---------------------------------------------------------------------------
;; macro binding at phase 0, transformer value at phase 1

(check-equal? (map transformer-def->datum p1-transformer-defs)
              '((transformer (module-ref p1 0 twice) 1 0)))

(check-equal? (phase1-store->datum p1-store)
              '(phase1-store
                (((module-ref p1 0 twice) <transformer:twice>)
                 ((module-ref p1 1 f) (closure f))
                 ((module-ref p1 1 g) 10))))

;; ---------------------------------------------------------------------------
;; p1 exports both phases

(check-equal? (map export-event->datum p1-exports)
              '((export twice macro (module-ref p1 0 twice) 0 unknown unknown defined)
                (export base value (module-ref p1 0 base) 0 unknown unknown defined)
                (export f value (module-ref p1 1 f) 1 unknown unknown defined)
                (export g value (module-ref p1 1 g) 1 unknown unknown defined)))

;; ---------------------------------------------------------------------------
;; p2: phase 0 imports the macro, phase 1 imports the values

(check-equal? (map binding-event->datum p2-imports)
              `((binding 0 macro (module-ref p1 0 twice) twice ,(scope-set-ids p2-base) 0 imported p1)
                (binding 0 value (module-ref p1 0 base) base ,(scope-set-ids p2-base) 0 imported p1)
                (binding 1 value (module-ref p1 1 f) f ,(scope-set-ids p2-base) 1 imported p1)
                (binding 1 value (module-ref p1 1 g) g ,(scope-set-ids p2-base) 1 imported p1)))

(check-equal? (phase-plan->datum p2-phase-plan)
              '(phase-plan 1
                 ((module-ref p2 1 n))
                 ((module-ref p2 1 n))))

(check-equal? (phase1-store->datum p2-store)
              '(phase1-store
                (((module-ref p1 0 twice) <transformer:twice>)
                 ((module-ref p1 1 f) (closure f))
                 ((module-ref p1 1 g) 10)
                 ((module-ref p2 1 n) 11))))

;; ---------------------------------------------------------------------------
;; phase-indexed queries

(check-equal? (map transformer-def->datum (list (car slv-twice-phase0)))
              '((transformer (module-ref p1 0 twice) 1 0)))
(check-equal? (cadr slv-twice-phase0) 'ok)

;; the phase-0 macro does not leak into phase 1
(check-equal? slv-twice-phase1 (list #f 'unbound))

;; a phase-1 value is not a transformer
(check-equal? slv-f-phase1 (list #f 'not-a-transformer))

(check-true free-id-twice-same)
(check-false free-id-twice-vs-f-phase1)
;; a macro-introduced identifier still resolves to the imported macro
(check-true free-id-introduced-twice)

;; ---------------------------------------------------------------------------
;; phase mismatch

(check-equal? (map diagnostic->datum phase-mismatch-diags)
              '((diagnostic require "phase mismatch for twice"
                            (require-req (only-in p1 twice) (p1) (value type macro label) 1 source #f 9))))

(printf "tests/legacy/phase: ok\n")
