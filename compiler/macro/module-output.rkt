#lang racket/base

;; Assemble the final macro-module from macro environment state.

(provide build-macro-module)

(require racket/list
         racket/vector
         "../common/api.rkt"
         "../common/diagnostics.rkt"
         "../common/error.rkt"
         "model.rkt"
         "interface.rkt"
         "protocol-projection.rkt")

(define (path-same? a b)
  (or (and (not a) (not b))
      (and a b (module-path=? a b))))

(define (build-macro-module path lang scope syntax definitions
                            local-bindings imported-bindings
                            provide-requests require-resolutions source-form)
  (define-values (macro-exports provide-diags)
    (resolve-macro-provides provide-requests local-bindings imported-bindings))
  (raise-diagnostics! provide-diags)

  (define macro-imports
    (for/list ([b (in-list imported-bindings)])
      (make-macro-import (macro-binding-name b)
                         (macro-binding-kind b)
                         (macro-binding-hname b)
                         (macro-binding-phase b)
                         (macro-binding-source-path b))))

  (define (effective-import? im)
    (for/or ([b (in-list imported-bindings)])
      (and (eq? (macro-import-name im) (macro-binding-name b))
           (eq? (macro-import-kind im) (macro-binding-kind b))
           (phase=? (macro-import-phase im) (macro-binding-phase b))
           (hname=? (macro-import-hname im) (macro-binding-hname b))
           (path-same? (macro-import-source-path im)
                       (macro-binding-source-path b)))))

  (define (effective-export? e)
    (for/or ([x (in-list macro-exports)])
      (and (eq? (macro-export-name e) (macro-export-name x))
           (phase=? (macro-export-phase e) (macro-export-phase x))
           (hname=? (macro-export-hname e) (macro-export-hname x)))))

  (define iface (assemble-macro-interface path lang macro-exports macro-imports))

  (define protocol
    (make-macro-protocol
     (for/list ([resolution (in-list require-resolutions)])
       (define r (car resolution))
       (define imports (cdr resolution))
       (make-macro-require (macro-require-request-form r)
                           (macro-require-request-paths r)
                           (macro-require-request-origin r)
                           (macro-require-request-replace? r)
                           (filter effective-import? imports)))
     (for/list ([r (in-list provide-requests)])
       (define specs (macro-provide-request-specs r))
       (define-values (exports _diags)
         (macro-provide-projection specs
                                   (macro-provide-request-phase r)
                                   local-bindings imported-bindings))
       (make-macro-provide (macro-provide-request-form r)
                           (macro-provide-request-origin r)
                           (macro-provide-request-replace? r)
                           (filter effective-export? exports)))))

  (make-macro-module path lang scope syntax definitions
                     (append local-bindings imported-bindings)
                     protocol iface source-form))
