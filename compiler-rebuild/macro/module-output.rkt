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
                            provide-requests require-requests source-form)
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

  (define iface
    (assemble-macro-interface path lang macro-exports macro-imports))

  (define protocol
    (macro-protocol
     (for/list ([r (in-list require-requests)])
       (define paths (macro-require-request-paths r))
       (macro-require (macro-require-request-form r)
                      paths
                      (macro-require-request-phase r)
                      (macro-require-request-origin r)
                      (macro-require-request-replace? r)
                      (for/list ([im (in-list macro-imports)]
                                 #:when (memq (macro-import-source-path im) paths))
                        im)))
     (for/list ([r (in-list provide-requests)])
       (macro-provide (macro-provide-request-form r)
                      (macro-provide-request-phase r)
                      (macro-provide-request-origin r)
                      (macro-provide-request-replace? r)
                      macro-exports))))

  (macro-module path lang scope syntax definitions
                (append local-bindings imported-bindings)
                protocol iface source-form))
