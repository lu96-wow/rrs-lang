#lang racket/base

;; Explicit mutable expansion state for one module.
;;
;; The module walker used to keep ~20 parallel local `set!` accumulators in one
;; function.  They are collected here as named fields so each pass can be
;; inspected and tested independently while preserving the original ordering.

(provide
 (struct-out prepared-macro)
 (struct-out prepared-phase-item)
 (struct-out expansion-state)
 make-expansion-state
 id-key
 same-name/phase?
 same-identity?
 next-form-index!
 next-prepare-index!
 state-add-syntax!
 state-add-require-resolution!
 state-add-provide-request!
 state-set-defined-table!
 state-set-definitions!
 state-set-bindings!
 state-set-import-bindings!
 state-set-phase-store!
 state-add-prepared-macro!
 state-add-prepared-phase-item!
 assign-definitions!
 remove-definition-data!
 remove-prepared-name-kind-phase!
 remove-name-kind-phase!)

(require racket/list
         "../common/api.rkt"
         "context.rkt"
         "model.rkt"
         "binding.rkt"
         "module-env.rkt")

(struct prepared-macro (id rhs hname binding state-box) #:transparent)
(struct prepared-phase-item (id rhs hname) #:transparent)

(struct expansion-state
  (world path lang source-dir module-scopes module-stx
   mectx phase-mectx phase-store
   syntax-rev require-resolutions-rev provide-requests-rev
   defined-table definitions-rev bindings-rev import-bindings-rev
   prepared-macros prepared-macro-order prepared-phase prepared-phase-items
   form-counter prepare-counter current-form-index)
  #:mutable)

(define (make-expansion-state world path lang module-scopes module-stx
                              mectx phase-store)
  (expansion-state
   world path lang (module-source-directory path) module-scopes module-stx
   mectx (struct-copy ectx mectx [phase phase-syntax]) phase-store
   '() '() '() (hash) '() '() '()
   (make-hash) '() (make-hash) '()
   0 0 (make-parameter 0)))

(struct binding-key (phase space name scope-ids) #:transparent)

(define (id-key phase space id)
  (binding-key phase space (stx-e id) (scope-set-ids (stx-scopes id))))

(define (same-name/phase? a b)
  (and (eq? (macro-binding-name a) (macro-binding-name b))
       (phase=? (macro-binding-phase a) (macro-binding-phase b))))

(define (same-identity? a b)
  (and (same-name/phase? a b)
       (hname=? (macro-binding-hname a) (macro-binding-hname b))))

(define (next-form-index! st)
  (define n (expansion-state-form-counter st))
  (set-expansion-state-form-counter! st (add1 n))
  n)

(define (next-prepare-index! st)
  (define n (expansion-state-prepare-counter st))
  (set-expansion-state-prepare-counter! st (add1 n))
  n)

(define (state-add-syntax! st form)
  (set-expansion-state-syntax-rev!
   st (cons form (expansion-state-syntax-rev st))))

(define (state-add-require-resolution! st resolution)
  (set-expansion-state-require-resolutions-rev!
   st (cons resolution (expansion-state-require-resolutions-rev st))))

(define (state-add-provide-request! st request)
  (set-expansion-state-provide-requests-rev!
   st (cons request (expansion-state-provide-requests-rev st))))

(define (state-set-defined-table! st table)
  (set-expansion-state-defined-table! st table))

(define (state-set-definitions! st definitions)
  (set-expansion-state-definitions-rev! st definitions))

(define (state-set-bindings! st bindings)
  (set-expansion-state-bindings-rev! st bindings))

(define (state-set-import-bindings! st bindings)
  (set-expansion-state-import-bindings-rev! st bindings))

(define (state-set-phase-store! st store)
  (set-expansion-state-phase-store! st store))

(define (state-add-prepared-macro! st rec)
  (hash-set! (expansion-state-prepared-macros st)
             (id-key phase-runtime 'macro (prepared-macro-id rec))
             rec)
  ;; Order lists are stored reversed for O(1) accumulation; passes reverse
  ;; them before source-order evaluation.
  (set-expansion-state-prepared-macro-order!
   st (cons rec (expansion-state-prepared-macro-order st))))

(define (state-add-prepared-phase-item! st item)
  (hash-set! (expansion-state-prepared-phase st)
             (id-key phase-syntax 'value (prepared-phase-item-id item))
             item)
  (set-expansion-state-prepared-phase-items!
   st (cons item (expansion-state-prepared-phase-items st))))

(define (assign-definitions! st reqs)
  (define-values (events table)
    (assign-macro-identities reqs
                             (expansion-state-path st)
                             (scope-set-ids (expansion-state-module-scopes st))
                             (expansion-state-defined-table st)))
  (state-set-defined-table! st table)
  (state-set-definitions!
   st
   (append (reverse (map macro-binding->macro-def events))
           (expansion-state-definitions-rev st)))
  (state-set-bindings!
   st
   (append (reverse events) (expansion-state-bindings-rev st)))
  events)

(define (remove-definition-data! st key-pred)
  (state-set-definitions!
   st
   (filter (lambda (d) (not (key-pred (macro-def-key d))))
           (expansion-state-definitions-rev st)))
  (state-set-bindings!
   st
   (filter (lambda (e) (not (key-pred (macro-binding-key e))))
           (expansion-state-bindings-rev st)))
  (state-set-import-bindings!
   st
   (filter (lambda (e) (not (key-pred (macro-binding-key e))))
           (expansion-state-import-bindings-rev st))))

(define (remove-prepared-name-kind-phase! st kind phase name scope-ids)
  (define-values (phase* space) (kind->phase/space kind))
  (define (matches? k)
    (and (phase=? (binding-key-phase k) phase*)
         (eq? (binding-key-space k) space)
         (eq? (binding-key-name k) name)
         (equal? (binding-key-scope-ids k) scope-ids)))
  (define prepared-macros (expansion-state-prepared-macros st))
  (for ([k (in-list (hash-keys prepared-macros))] #:when (matches? k))
    (hash-remove! prepared-macros k))
  (define prepared-phase (expansion-state-prepared-phase st))
  (for ([k (in-list (hash-keys prepared-phase))] #:when (matches? k))
    (hash-remove! prepared-phase k))
  (set-expansion-state-prepared-macro-order!
   st
   (filter (lambda (rec)
             (not (matches? (id-key phase-runtime 'macro
                                    (prepared-macro-id rec)))))
           (expansion-state-prepared-macro-order st)))
  (set-expansion-state-prepared-phase-items!
   st
   (filter (lambda (item)
             (not (matches? (id-key phase-syntax 'value
                                    (prepared-phase-item-id item)))))
           (expansion-state-prepared-phase-items st))))

(define (remove-name-kind-phase! st kind phase name scope-ids)
  (remove-definition-data!
   st
   (lambda (k)
     (and (eq? (macro-entry-key-kind k) kind)
          (phase=? (macro-entry-key-phase k) phase)
          (eq? (macro-entry-key-name k) name)
          (equal? (macro-entry-key-scopes k) scope-ids))))
  (remove-prepared-name-kind-phase! st kind phase name scope-ids))
