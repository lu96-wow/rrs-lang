#lang racket/base

;; Module environment pass: collect letrec-visible macro/phase definitions
;; before body expansion, then force phase values and transformers.

(provide run-env-pass!)

(require racket/list
         "../common/api.rkt"
         "../common/error.rkt"
         "context.rkt"
         "expand-basic.rkt"
         "model.rkt"
         "module-state.rkt"
         "module-plan.rkt"
         "module-forms.rkt"
         "module-phase.rkt"
         "module-env.rkt"
         "binding.rkt"
         "phase-expand.rkt"
         "phase-env.rkt"
         "phase-store.rkt")

(define (env-prepare-syntaxes! st h replace?)
  (define-values (ids rhs) (define-parts h '#%define-syntaxes))
  (when replace?
    (for ([id (in-list ids)])
      (remove-name-kind-phase! st 'transformer phase-runtime (stx-e id)
                               (scope-set-ids (stx-scopes id)))))
  (define events
    (assign-definitions!
     st
     (for/list ([id (in-list ids)])
       (macro-def-req 'transformer phase-runtime id
                      (next-prepare-index! st) (syntax-origin h)))))
  (for ([id (in-list ids)] [be (in-list events)])
    (define hn (macro-binding-hname be))
    (define rec (prepared-macro id rhs hn be (box #f)))
    (state-add-prepared-macro! st rec)
    (define placeholder
      (lambda (stx)
        ((force-prepared-macro! st rec) stx)))
    (add-binding! (expansion-state-world st) (stx-scopes id) 'macro (stx-e id)
                  (make-binding 'transformer (cons hn placeholder) hn)
                  phase-runtime replace?)))

(define (env-prepare-phase! st h replace?)
  (define items (phase-definition-items h (expansion-state-phase-mectx st)))
  (when replace?
    (for ([item (in-list items)])
      (define id (car item))
      (remove-name-kind-phase! st 'phase-value phase-syntax (stx-e id)
                               (scope-set-ids (stx-scopes id)))))
  (define events
    (assign-definitions!
     st
     (for/list ([item (in-list items)])
       (macro-def-req 'phase-value phase-syntax (car item)
                      (next-prepare-index! st) (syntax-origin h)))))
  (for ([item (in-list items)] [be (in-list events)])
    (define id (car item))
    (define hn (macro-binding-hname be))
    (state-add-prepared-phase-item!
     st (prepared-phase-item id (cadr item) hn))
    (add-binding! (expansion-state-world st) (stx-scopes id) 'value (stx-e id)
                  (make-binding 'variable (hname-id hn) hn)
                  phase-syntax replace?)))

(define (force-prepared-phase! st)
  (define phase-mectx (expansion-state-phase-mectx st))
  (for ([item (in-list (reverse (expansion-state-prepared-phase-items st)))])
    (define rhs (prepared-phase-item-rhs item))
    (define hn (prepared-phase-item-hname item))
    (define rhs* (expand-phase rhs phase-mectx))
    (define v (evaluate-phase rhs* phase-mectx))
    (eval-frame-define! (ectx-phase-env phase-mectx)
                        (hname-id hn) v)
    (state-set-phase-store!
     st
     (phase-store-set
      (expansion-state-phase-store st)
      hn
      (eval-frame-lookup-box (ectx-phase-env phase-mectx)
                             (hname-id hn))))))

(define (force-prepared-macro! st rec)
  (define id (prepared-macro-id rec))
  (define rhs (prepared-macro-rhs rec))
  (define hn (prepared-macro-hname rec))
  (define state (prepared-macro-state-box rec))
  (define current (unbox state))
  (cond
    [(procedure? current) current]
    [(eq? current 'evaluating)
     (raise-syntax-error 'macro
                         "macro transformer used before its initialization"
                         id)]
    [else
     (set-box! state 'evaluating)
     (define phase-mectx (expansion-state-phase-mectx st))
     (define rhs* (expand-phase rhs phase-mectx))
     (define proc (evaluate-phase rhs* phase-mectx))
     (set-box! state proc)
     (add-binding! (expansion-state-world st) (stx-scopes id) 'macro (stx-e id)
                   (make-binding 'transformer (cons hn proc) hn)
                   phase-runtime #t)
     (state-set-phase-store!
      st (phase-store-set (expansion-state-phase-store st) hn proc))
     proc]))

(define (force-prepared-macros! st)
  (for ([rec (in-list (reverse (expansion-state-prepared-macro-order st)))])
    (force-prepared-macro! st rec)))

(define (scan-form st f replace? handle-require! record-export!)
  (define head (syntax-head-symbol f))
  (case head
    [(begin)
     (if (core-head? st f 'begin)
         (let ([e (syntax-list-elements f)])
           (plan-begin
            f
            (for/list ([x (in-list (cdr e))])
              (scan-form st x replace? handle-require! record-export!))))
         (plan-walk f))]
    [(replace)
     (define e (syntax-list-elements f))
     (unless (and e (= (length e) 2))
       (raise-syntax-error 'replace "expected (replace form)" f))
     (define inner0 (cadr e))
     ;; Expand a leading module-level macro (notably `define` ->
     ;; `#%define-values`) before planning the wrapped form.
     (define inner (expand-head inner0 (expansion-state-mectx st)))
     (define inner-plan
       (scan-form st inner #t handle-require! record-export!))
     (case (form-plan-kind inner-plan)
       [(skip) (plan-skip)]
       [(emit)
        ;; Protocol forms and pure definitions have already been normalized;
        ;; keep the replace wrapper around the normalized inner form.
        (plan-emit (make-replace-form f (form-plan-form inner-plan)))]
       [else (plan-replace f inner-plan)])]
    [(define-syntax)
     (define h (expand-head f (expansion-state-mectx st)))
     (env-prepare-syntaxes! st h replace?)
     (plan-skip)]
    [(#%define-syntaxes)
     (if (core-head? st f '#%define-syntaxes)
         (begin
           (env-prepare-syntaxes! st f replace?)
           (plan-skip))
         (plan-walk f))]
    [(begin-for-syntax)
     (if (core-head? st f 'begin-for-syntax)
         (begin
           (env-prepare-phase! st f replace?)
           (plan-skip))
         (plan-walk f))]
    [(require)
     (plan-emit (handle-require! f replace?))]
    [(provide)
     (plan-emit (record-export! f replace?))]
    [(layout-bind bind-rt-entry) (plan-emit f)]
    [else (plan-walk f)]))

(define (run-env-pass! st body-forms handle-require! record-export!)
  (define plans
    (for/list ([f (in-list body-forms)])
      (scan-form st f #f handle-require! record-export!)))
  (force-prepared-phase! st)
  (force-prepared-macros! st)
  (set-expansion-state-form-counter!
   st (expansion-state-prepare-counter st))
  plans)
