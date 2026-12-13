#lang racket/base

;; spec/phase.rkt — phase as explicit data.
;;
;; Rules this page fixes (borrowing the Racket idea, not its implementation):
;;
;;   1. A binding lives at an explicit phase.  `define-syntax` creates a
;;      *phase-0 macro binding*; the transformer value is evaluated at phase 1
;;      and stored in the phase-1 store under the same hname.
;;   2. `begin-for-syntax` contributes to ONE phase-1 definition body per
;;      module, no matter how many forms it is split across.  The body is a
;;      letrec group: every slot is allocated before any RHS is evaluated.
;;   3. A phase-N expansion sees only phase-N bindings.  `(require
;;      (for-syntax lib))` imports at phase 1; `(provide (for-syntax ...))`
;;      exports at phase 1.
;;   4. `syntax-local-value` and `free-identifier=?` take the phase as an
;;      argument.  There is no "current phase" inference.
;;
;; The only non-data edge is the *value* inside `phase1-store` (a transformer
;; closure).  Everything about it — hname, eval phase, defining form, slot —
;; is data.

(provide
 (struct-out transformer-def)
 (struct-out phase-body)
 (struct-out phase-plan)
 transformer-defs-of
 transformer-defs->hash
 collect-phase-body
 plan-phase-body
 syntax-local-value
 free-identifier=?-at
 for-syntax-require-req
 for-syntax-provide-req
 transformer-def->datum
 phase-body->datum
 phase-plan->datum
 (all-from-out "../../frontend/phase1-store.rkt"))

(require racket/list
         "../../common/api.rkt"
         "../../frontend/spec.rkt"
         "../../frontend/binding.rkt"
         "../../frontend/interface.rkt"
         "../../frontend/phase1-store.rkt")

;; ---------------------------------------------------------------------------
;; transformer values: the macro binding and its phase-1 value are separate

;; `macro-hname` is the hname of the phase-0 macro binding.  `eval-phase` is
;; the phase where the transformer body is evaluated (binding phase + 1).
;; The closure itself lives in `phase1-store`; the spec carries the ref.
(struct transformer-def (macro-hname eval-phase form-index) #:transparent)

;; Every local macro binding contributes one transformer value at phase+1.
;; Imported macro bindings do not: they reuse the provider's hname, so the
;; provider's transformer is already in the merged table.
(define (transformer-defs-of bindings)
  (for/list ([be (in-list bindings)]
             #:when (and (eq? (binding-event-space be) 'macro)
                         (not (eq? (binding-event-origin be) 'imported))))
    (transformer-def (binding-event-hname be)
                     (add1 (binding-event-phase be))
                     (binding-event-form-index be))))

(define (transformer-defs->hash defs)
  (for/hash ([d (in-list defs)])
    (values (transformer-def-macro-hname d) d)))

;; ---------------------------------------------------------------------------
;; begin-for-syntax: one phase body per module, one letrec group

;; All `begin-for-syntax` forms of a module are spliced into one body.
;; `definitions` are `def-req`s, already in source order.
(struct phase-body (phase definitions) #:transparent)

(define (collect-phase-body phase def-reqs)
  (phase-body phase
              (sort (filter (lambda (r) (= phase (def-req-phase r))) def-reqs)
                    < #:key def-req-form-index)))

;; The plan separates "slots" from "evaluation order".  Every slot exists
;; before the first RHS runs; that is the letrec guarantee, and it holds even
;; when the definitions come from several begin-for-syntax forms.
(struct phase-plan (phase definitions eval-order) #:transparent)

(define (plan-phase-body body bindings)
  (define phase (phase-body-phase body))
  (define defs
    (sort (filter (lambda (be) (= phase (binding-event-phase be))) bindings)
          < #:key binding-event-form-index))
  (phase-plan phase defs defs))

;; ---------------------------------------------------------------------------
;; phase-indexed lookup

;; -> (values transformer-def | #f, 'ok | 'unbound | 'ambiguous | 'not-a-transformer)
;;
;; A phase-0 macro queried at phase 1 is unbound: bindings do not leak across
;; phases.  A value binding reported at the requested phase is
;; 'not-a-transformer.
(define (syntax-local-value id bindings transformers phase)
  (define-values (mbe mwhy) (lookup-binding id bindings phase 'macro))
  (cond
    [(eq? mwhy 'ambiguous) (values #f 'ambiguous)]
    [mbe
     (define d (hash-ref transformers (binding-event-hname mbe) #f))
     (if d (values d 'ok) (values #f 'not-a-transformer))]
    [else
     (define-values (vbe vwhy) (lookup-binding id bindings phase 'value))
     (cond
       [(eq? vwhy 'ambiguous) (values #f 'ambiguous)]
       [vbe (values #f 'not-a-transformer)]
       [else (values #f 'unbound)])]))

;; Explicit phase and space.  Two unbound identifiers compare by spelling,
;; matching free-identifier=?; otherwise identity is the hname.
(define (free-identifier=?-at a b bindings phase space)
  (define-values (ba ba-status) (lookup-binding a bindings phase space))
  (define-values (bb bb-status) (lookup-binding b bindings phase space))
  (when (or (eq? ba-status 'ambiguous) (eq? bb-status 'ambiguous))
    (error 'free-identifier=?-at "ambiguous identifier"))
  (cond
    [(and ba bb) (hname=? (binding-event-hname ba) (binding-event-hname bb))]
    [(and (not ba) (not bb)) (eq? (stx-e a) (stx-e b))]
    [else #f]))

;; ---------------------------------------------------------------------------
;; for-syntax request helpers (the syntax-level `(for-syntax ...)` wrapper is
;; parsed by the expander; this page only fixes the resulting data)

(define (for-syntax-require-req spec form-index)
  (require-req spec
               (require-spec-paths spec)
               (require-spec-spaces spec)
               1 'source #f form-index))

(define (for-syntax-provide-req specs override? form-index)
  (provide-req 1 specs 'source override? form-index))

;; ---------------------------------------------------------------------------
;; datum views

(define (transformer-def->datum d)
  (list 'transformer
        (hname->datum (transformer-def-macro-hname d))
        (transformer-def-eval-phase d)
        (transformer-def-form-index d)))

(define (phase-body->datum b)
  (list 'phase-body
        (phase-body-phase b)
        (map def-req->datum (phase-body-definitions b))))

(define (phase-plan->datum p)
  (list 'phase-plan
        (phase-plan-phase p)
        (map (lambda (be) (hname->datum (binding-event-hname be)))
             (phase-plan-definitions p))
        (map (lambda (be) (hname->datum (binding-event-hname be)))
             (phase-plan-eval-order p))))
