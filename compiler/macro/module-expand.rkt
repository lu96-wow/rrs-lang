#lang racket/base

;; Module macro expansion driver.
;;
;; The work is split across explicit passes and state:
;;   module-state.rkt      mutable per-module expansion state and prepared bindings
;;   module-forms.rkt      form classification/rebuilding helpers
;;   module-require.rkt    require/provide protocol handling
;;   module-env-pass.rkt   letrec environment collection + phase forcing
;;   module-body-pass.rkt  body macro expansion + replace handling
;;
;; This module owns only module setup/teardown and pass orchestration.

(provide expand-module)

(require racket/list
         racket/match
         "../common/api.rkt"
         "../common/error.rkt"
         "context.rkt"
         "initial-env.rkt"
         "phase-env.rkt"
         "phase-store.rkt"
         "module-state.rkt"
         "module-require.rkt"
         "module-env-pass.rkt"
         "module-body-pass.rkt"
         "module-output.rkt")

(define (expand-module module-stx
                       [require-handler #f]
                       #:provide-handler [provide-handler #f]
                       #:phase-store [phase-store empty-phase-store]
                       #:scope-world [scope-world #f])
  (define world (or scope-world
                    (error 'expand-module "missing #:scope-world")))
  (define els (syntax-list-elements module-stx))
  (unless (and els (>= (length els) 4))
    (raise-syntax-error 'module "expected (module path lang form ...)" module-stx))
  (match-define (list _ path-stx lang-stx body ...) els)
  (define path (datum->module-path (stx->datum path-stx)))
  (unless (symbol? (stx-e lang-stx))
    (raise-syntax-error 'module "module language must be a symbol" lang-stx))
  (define lang (stx-e lang-stx))

  (define module-scope (new-scope world 'module))
  (define module-scopes (scope-set-add empty-scope-set module-scope))
  (define body*
    (for/list ([f (in-list body)])
      (add-syntax-scope f module-scope)))

  (define mectx (make-ectx world (make-initial-env)
                           #:context 'module
                           #:phase-env (make-phase-frame)))
  (define st (make-expansion-state world path lang module-scopes module-stx
                                   mectx phase-store))

  (define (handle-require! req-form replace?)
    (handle-require-form! st req-form replace? require-handler))
  (define (record-export! form replace?)
    (record-export-request! st form replace? provide-handler))

  (define plans (run-env-pass! st body* handle-require! record-export!))
  (run-body-pass! st plans handle-require! record-export!)

  (values
   (build-macro-module path lang
                       (expansion-state-module-scopes st)
                       (reverse (expansion-state-syntax-rev st))
                       (reverse (expansion-state-definitions-rev st))
                       (reverse (expansion-state-bindings-rev st))
                       (reverse (expansion-state-import-bindings-rev st))
                       (reverse (expansion-state-provide-requests-rev st))
                       (reverse (expansion-state-require-resolutions-rev st))
                       module-stx)
   (expansion-state-phase-store st)))
