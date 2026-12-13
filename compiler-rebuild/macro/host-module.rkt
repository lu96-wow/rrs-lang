#lang racket/base

;; Host modules: compiler-provided modules whose macro implementations are
;; Racket procedures.  They expose a macro-interface only.

(provide (struct-out host-module)
         make-host-module)

(require racket/list
         "../common/api.rkt"
         "model.rkt"
         "protocol-projection.rkt"
         "phase1-store.rkt")

(struct host-module (path lang interface transformers) #:transparent)
;; interface    : macro-interface
;; transformers : phase1-store

(define (make-host-module path lang transformers)
  (define names (sort (hash-keys transformers) symbol<?))
  (define exports
    (for/list ([name (in-list names)])
      (define hn (make-module-hname 'macro path phase-runtime name name))
      (macro-export name 'transformer hn phase-runtime 'defined)))
  (define store
    (for/fold ([store empty-phase1-store]) ([name (in-list names)])
      (phase1-store-set store
                        (make-module-hname 'macro path phase-runtime name name)
                        (hash-ref transformers name))))
  (host-module path lang
               (assemble-macro-interface path lang exports '())
               store))
