#lang racket/base

;; Assemble the final macro-module from macro environment state.
;;
;; This is a pure projection step: resolve macro exports, build the macro
;; interface, and build the macro protocol view.

(provide build-macro-module)

(require racket/list
         "../common/api.rkt"
         "../common/error.rkt"
         "model.rkt"
         "interface.rkt"
         "protocol-projection.rkt")

(define (build-macro-module path lang scope syntax definitions
                            local-bindings imported-bindings
                            provide-requests require-resolutions source-form)
  (define-values (macro-exports provide-diags)
    (resolve-macro-provides provide-requests local-bindings imported-bindings))
  (raise-diagnostics! provide-diags)

  (define macro-imports
    (for/list ([b (in-list imported-bindings)])
      (macro-import (macro-binding-name b)
                    (macro-binding-kind b)
                    (macro-binding-hname b)
                    (macro-binding-phase b)
                    (macro-binding-source-path b))))

  ;; A request's projection can contain an import/export later superseded by a
  ;; replacing form.  Keep the per-request data, but only for identities that
  ;; are still effective.
  (define (effective-import? im)
    (for/or ([b (in-list imported-bindings)])
      (and (eq? (macro-import-name im) (macro-binding-name b))
           (eq? (macro-import-kind im) (macro-binding-kind b))
           (= (macro-import-phase im) (macro-binding-phase b))
           (hname=? (macro-import-hname im) (macro-binding-hname b))
           (equal? (macro-import-source-path im)
                   (macro-binding-source-path b)))))

  (define (effective-export? e)
    (for/or ([x (in-list macro-exports)])
      (and (eq? (macro-export-name e) (macro-export-name x))
           (= (macro-export-phase e) (macro-export-phase x))
           (hname=? (macro-export-hname e) (macro-export-hname x)))))

  (define iface
    (assemble-macro-interface path lang macro-exports macro-imports))

  (define protocol
    (macro-protocol
     (for/list ([resolution (in-list require-resolutions)])
       (define r (car resolution))
       (define imports (cdr resolution))
       (macro-require (macro-require-request-form r)
                      (macro-require-request-paths r)
                      (macro-require-request-phase r)
                      (macro-require-request-origin r)
                      (macro-require-request-replace? r)
                      (filter effective-import? imports)))
     (for/list ([r (in-list provide-requests)])
       (define-values (exports _diags)
         (macro-provide-projection (macro-provide-request-specs r)
                                   (macro-provide-request-phase r)
                                   local-bindings imported-bindings))
       (macro-provide (macro-provide-request-form r)
                      (macro-provide-request-phase r)
                      (macro-provide-request-origin r)
                      (macro-provide-request-replace? r)
                      (filter effective-export? exports)))))

  (macro-module path lang scope syntax definitions
                (append local-bindings imported-bindings)
                protocol iface source-form))
