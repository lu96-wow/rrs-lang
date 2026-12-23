#lang racket/base

;; Pure-ish helpers for classifying and rebuilding module-level forms.
;; All state dependence is passed explicitly through an `expansion-state`.

(provide define-parts
         make-replace-form
         wrap-language-replace
         classify-form
         core-head?
         expand-define-values-form
         collect-emissions)

(require racket/list
         "../common/api.rkt"
         "../common/error.rkt"
         "context.rkt"
         "expand-basic.rkt"
         "head.rkt"
         "module-state.rkt")

(define (define-parts h who)
  (define e (syntax-list-elements h))
  (unless (and e (= (length e) 3))
    (raise-syntax-error who (format "expected (~a (id ...) rhs)" who) h))
  (define ids (syntax-list-elements (cadr e)))
  (unless (and ids (andmap identifier? ids))
    (raise-syntax-error who "expected a list of identifiers" h))
  (values ids (caddr e)))

(define (make-replace-form outer inner)
  (make-form-syntax 'replace (stx-srcloc outer) (stx-scopes outer)
                    (list inner) (stx-props outer)))

(define (wrap-language-replace st h)
  (make-replace-form h (expand-generic h (expansion-state-mectx st))))

;; Classify a form's head.  #f means the form has no identifier head
;; (improper/atom), which is an expression as far as the walker is concerned.
(define (classify-form st h context)
  (define e (syntax-list-elements h))
  (and e
       (pair? e)
       (identifier? (car e))
       (classify-head (car e) (expansion-state-mectx st) context)))

;; True only when `f` currently resolves to the named core form.  This keeps
;; a module-level macro that shadows `begin` / `begin-for-syntax` /
;; `#%define-syntaxes` from being treated as the core form by the env pass.
(define (core-head? st f tag)
  (define hr (classify-form st f 'module-top))
  (and hr
       (eq? (head-ref-kind hr) 'core)
       (eq? (head-ref-tag hr) tag)))

(define (expand-define-values-form st h)
  (define e (syntax-list-elements h))
  (define-values (ids rhs) (define-parts h '#%define-values))
  ;; Value definitions belong to the language core.  The macro frontend only
  ;; expands macros in the RHS and preserves the form; it does not allocate a
  ;; value binding or insert a value definition.
  (define rhs* (expand-generic rhs (expansion-state-mectx st)))
  (make-form-syntax '#%define-values (stx-srcloc h) (stx-scopes h)
                    (list (syntax-list-rebuild ids
                                               (stx-srcloc (cadr e))
                                               (stx-scopes (cadr e)))
                          rhs*)))

;; Run a walk step while collecting only the forms it emits, in source order.
(define (collect-emissions st thunk)
  (define saved (expansion-state-syntax-rev st))
  (set-expansion-state-syntax-rev! st '())
  (with-handlers ([exn? (lambda (e)
                          (set-expansion-state-syntax-rev! st saved)
                          (raise e))])
    (thunk)
    (define emitted (reverse (expansion-state-syntax-rev st)))
    (set-expansion-state-syntax-rev! st saved)
    emitted))
