#lang racket/base

;; Compiler-provided host modules exposing macro transformers.

(provide host-module? make-host-module
         host-module-path host-module-lang host-module-interface
         host-module-transformers)

(require racket/list
         "../common/api.rkt"
         "model.rkt"
         "protocol-projection.rkt"
         "phase-store.rkt")

(struct host-module (path lang interface transformers)
  #:property prop:printable
  (lambda (self)
    (list 'host-module
          (module-path->datum (host-module-path self))
          (host-module-lang self)
          (macro-interface->datum (host-module-interface self)))))

(define (make-host-module path lang transformers)
  (define p (datum->module-path path))
  (define names (sort (hash-keys transformers) symbol<?))
  (define exports
    (for/list ([name (in-list names)])
      (define hn (make-module-hname 'macro p phase-runtime name name))
      (make-macro-export name 'transformer hn phase-runtime 'defined)))
  (define store
    (for/fold ([store empty-phase-store])
              ([name (in-list names)])
      (phase-store-set store
                       (make-module-hname 'macro p phase-runtime name name)
                       (hash-ref transformers name))))
  (host-module p lang
               (assemble-macro-interface p lang exports '())
               store))
