#lang racket/base

;; spec/phase/dump.rkt — print the phase products as s-expressions.

(require "../legacy/binding.rkt"
         "../legacy/interface.rkt"
         "../../common/diagnostic.rkt"
         "phase.rkt"
         "example.rkt")

(define (show label datum)
  (printf "~a\n~s\n\n" label datum))

(show "p1: phase body (both begin-for-syntax forms)"
      (phase-body->datum p1-phase-body))
(show "p1: phase plan (slots before evaluation)"
      (phase-plan->datum p1-phase-plan))
(show "p1: transformer definitions (macro binding phase 0, value phase 1)"
      (map transformer-def->datum p1-transformer-defs))
(show "p1: phase1 store"
      (phase1-store->datum p1-store))
(show "p1: exports (phase 0 + phase 1)"
      (map export-event->datum p1-exports))

(show "p2: imports (phase 0 macro + phase 1 values)"
      (map binding-event->datum p2-imports))
(show "p2: phase plan"
      (phase-plan->datum p2-phase-plan))
(show "p2: phase1 store"
      (phase1-store->datum p2-store))

(show "syntax-local-value twice @ phase 0"
      (list (and (car slv-twice-phase0)
                 (transformer-def->datum (car slv-twice-phase0)))
            (cadr slv-twice-phase0)))
(show "syntax-local-value twice @ phase 1"
      slv-twice-phase1)
(show "syntax-local-value f @ phase 1"
      slv-f-phase1)

(show "free-identifier=? twice/twice @ phase 0" free-id-twice-same)
(show "free-identifier=? twice/f @ phase 1" free-id-twice-vs-f-phase1)
(show "free-identifier=? introduced-twice/twice @ phase 0" free-id-introduced-twice)

(show "phase mismatch: (for-syntax (only-in p1 (macro twice)))"
      (map diagnostic->datum phase-mismatch-diags))
