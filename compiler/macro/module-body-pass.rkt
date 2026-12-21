#lang racket/base

;; Module body expansion pass.  Runs after the environment pass has prepared
;; letrec-visible macro/phase bindings.

(provide run-body-pass!)

(require racket/list
         "../common/api.rkt"
         "../common/error.rkt"
         "context.rkt"
         "expand-basic.rkt"
         "head.rkt"
         "model.rkt"
         "module-state.rkt"
         "module-plan.rkt"
         "module-forms.rkt"
         "module-env.rkt"
         "binding.rkt"
         "module-phase.rkt"
         "phase-expand.rkt"
         "phase-env.rkt"
         "phase-store.rkt")

(define (run-body-pass! st plans handle-require! record-export!)
  (define mectx (expansion-state-mectx st))
  (define phase-mectx (expansion-state-phase-mectx st))
  (define current-form-index (expansion-state-current-form-index st))

  (define (expand-define-values! h _replace?)
    (state-add-syntax! st (expand-define-values-form st h)))

  (define (expand-define-syntaxes! h replace?)
    (define-values (ids rhs) (define-parts h '#%define-syntaxes))
    (define prepared
      (for/list ([id (in-list ids)])
        (hash-ref (expansion-state-prepared-macros st)
                  (id-key phase-runtime 'macro id) #f)))
    (cond
      [(andmap values prepared) (void)]
      [(ormap values prepared)
       (raise-syntax-error '#%define-syntaxes
                           "mixed prepared/dynamic macro definition" h)]
      [else
       (define rhs* (expand-phase rhs phase-mectx))
       (define proc (evaluate-phase rhs* phase-mectx))
       (when replace?
         (for ([id (in-list ids)])
           (remove-name-kind-phase! st 'transformer phase-runtime (stx-e id)
                                    (scope-set-ids (stx-scopes id)))))
       (define events
         (assign-definitions!
          st
          (for/list ([id (in-list ids)])
            (macro-def-req 'transformer phase-runtime id
                           (current-form-index) (syntax-origin h)))))
       (for ([id (in-list ids)] [be (in-list events)])
         (define hn (macro-binding-hname be))
         (define name (stx-e id))
         (add-binding! (expansion-state-world st) (stx-scopes id) 'macro name
                       (make-binding 'transformer (cons hn proc) hn)
                       phase-runtime replace?)
         (state-set-phase-store!
          st (phase-store-set (expansion-state-phase-store st) hn proc)))]))

  (define (expand-begin-for-syntax! h)
    (define phase-ctx (struct-copy ectx mectx [phase phase-syntax]))
    ;; Source begin-for-syntax forms were collected by the environment pass and
    ;; evaluated as one module-wide phase body.  Dynamic forms still use this
    ;; local path.
    (define items (phase-definition-items h phase-ctx))
    (define prepared
      (for/list ([item (in-list items)])
        (hash-ref (expansion-state-prepared-phase st)
                  (id-key phase-syntax 'value (car item)) #f)))
    (cond
      [(andmap values prepared) (void)]
      [(ormap values prepared)
       (raise-syntax-error 'begin-for-syntax
                           "mixed prepared/dynamic phase definition" h)]
      [else
       (define events
         (assign-definitions!
          st
          (for/list ([item (in-list items)])
            (macro-def-req 'phase-value phase-syntax (car item)
                           (current-form-index) (syntax-origin h)))))
       (for ([item (in-list items)] [be (in-list events)])
         (define id (car item))
         (add-binding! (expansion-state-world st) (stx-scopes id) 'value (stx-e id)
                       (make-binding 'variable (hname-id (macro-binding-hname be))
                                     (macro-binding-hname be))
                       phase-syntax))
       (for ([item (in-list items)] [be (in-list events)])
         (define hn (macro-binding-hname be))
         (define rhs* (expand-phase (cadr item) phase-mectx))
         (define v (evaluate-phase rhs* phase-mectx))
         (eval-frame-define! (ectx-phase-env phase-mectx)
                             (hname-id hn) v)
         (state-set-phase-store!
          st
          (phase-store-set
           (expansion-state-phase-store st)
           hn
           (eval-frame-lookup-box (ectx-phase-env phase-mectx)
                                  (hname-id hn)))))]))

  (define (emit-expression! h replace?)
    (state-add-syntax!
     st
     (if replace?
         (wrap-language-replace st h)
         (expand-generic h mectx))))

  (define (handle-replace-inner! outer inner)
    (define hr (classify-form st inner 'module-top))
    (case (and hr (head-ref-kind hr))
      [(protocol)
       (case (head-ref-symbol hr)
         [(require)
          (define inner* (handle-require! inner #t))
          (state-add-syntax! st (make-replace-form outer inner*))]
         [(provide)
          (define inner* (record-export! inner #t))
          (state-add-syntax! st (make-replace-form outer inner*))]
         [(layout-bind bind-rt-entry)
          (state-add-syntax! st outer)]
         [else
          (raise-syntax-error 'replace
                              "cannot replace this protocol form"
                              inner)])]
      [(core)
       (case (head-ref-tag hr)
         [(#%define-values)
          ;; Value definition: expand macros in the RHS, then keep the replace
          ;; wrapper so the language core applies replace semantics.
          (define inner* (expand-define-values-form st inner))
          (state-add-syntax! st (make-replace-form outer inner*))]
         [(#%define-syntaxes) (expand-define-syntaxes! inner #t)]
         [(begin)
          ;; Rebuild the begin from language-facing children only; pure macro
          ;; definitions were prepared in the environment pass and must not
          ;; leak into the language core.
          (define ie (syntax-list-elements inner))
          ;; The outer replace wrapper covers every child, so emit the children
          ;; without individual replace wrappers.
          (define emitted
            (collect-emissions
             st
             (lambda ()
               (for ([f (in-list (cdr ie))])
                 (walk-unplanned! (stx-inherit-origin f inner) #f)))))
          (unless (null? emitted)
            (define inner*
              (make-form-syntax 'begin (stx-srcloc inner) (stx-scopes inner)
                                emitted))
            (state-add-syntax!
             st
             (make-form-syntax 'replace (stx-srcloc outer)
                               (stx-scopes outer) (list inner*))))]
         [else
          (state-add-syntax! st (wrap-language-replace st inner))])]
      [else
       (state-add-syntax! st (wrap-language-replace st inner))]))

  (define (handle-unplanned-replace! h)
    (define e (syntax-list-elements h))
    (unless (and e (= (length e) 2))
      (raise-syntax-error 'replace "expected (replace form)" h))
    (define inner0 (stx-inherit-origin (cadr e) h))
    (define inner (expand-head inner0 mectx))
    (handle-replace-inner! h inner))

  (define (handle-planned-replace! outer inner-plan)
    (case (form-plan-kind inner-plan)
      [(skip) (void)]
      [(emit)
       (state-add-syntax!
        st (make-replace-form outer (form-plan-form inner-plan)))]
      [(begin)
       (define inner (form-plan-form inner-plan))
       (define emitted
         (collect-emissions
          st
          (lambda ()
            (for ([child (in-list (form-plan-children inner-plan))])
              (walk-plan! child #f)))))
       (unless (null? emitted)
         (define inner*
           (make-form-syntax 'begin (stx-srcloc inner) (stx-scopes inner)
                             emitted))
         (state-add-syntax!
          st
          (make-form-syntax 'replace (stx-srcloc outer)
                            (stx-scopes outer) (list inner*))))]
      [(walk)
       (handle-replace-inner! outer (form-plan-form inner-plan))]
      [(replace)
       (handle-replace-inner! outer (form-plan-form inner-plan))]))

  (define (walk-unplanned! f replace?)
    (define h (expand-head f mectx))
    (define hr (classify-form st h 'module-top))
    (case (and hr (head-ref-kind hr))
      [(protocol)
       (case (head-ref-symbol hr)
         [(require)
          (state-add-syntax! st (handle-require! h replace?))]
         [(provide)
          (state-add-syntax! st (record-export! h replace?))]
         [(layout-bind bind-rt-entry)
          (state-add-syntax! st h)]
         [(replace) (handle-unplanned-replace! h)]
         [else (raise-syntax-error 'module "unknown protocol form" h)])]
      [(core)
       (case (head-ref-tag hr)
         [(begin)
          (define e (syntax-list-elements h))
          (for ([x (in-list (cdr e))])
            (walk-unplanned! (stx-inherit-origin x h) replace?))]
         [(#%define-values) (expand-define-values! h replace?)]
         [(#%define-syntaxes) (expand-define-syntaxes! h replace?)]
         [(begin-for-syntax) (expand-begin-for-syntax! h)]
         [else (emit-expression! h replace?)])]
      [else (emit-expression! h replace?)]))

  (define (walk-plan! plan [replace? #f])
    (case (form-plan-kind plan)
      [(skip) (void)]
      [(emit) (state-add-syntax! st (form-plan-form plan))]
      [(walk) (walk-unplanned! (form-plan-form plan) replace?)]
      [(begin)
       (for ([child (in-list (form-plan-children plan))])
         (walk-plan! child replace?))]
      [(replace)
       (handle-planned-replace! (form-plan-form plan)
                                (form-plan-inner plan))]))

  (for ([plan (in-list plans)]) (walk-plan! plan)))
