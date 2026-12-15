#lang racket/base

;; Host modules: compiler-provided modules whose macro implementations are
;; Racket procedures.  They expose a macro-interface only.

(provide host-module? make-host-module
         host-module-path host-module-lang host-module-interface
         host-module-transformers)

(require racket/list
         "../common/api.rkt"
         "model.rkt"
         "protocol-projection.rkt"
         "phase-store.rkt")

(define (host-module? x) (tagged-list? x 'host-module))
(define (host-module path lang interface transformers)
  (list 'host-module path lang interface transformers))
(define (host-module-path h) (list-ref h 1))
(define (host-module-lang h) (list-ref h 2))
(define (host-module-interface h) (list-ref h 3))
(define (host-module-transformers h) (list-ref h 4))
;; interface    : macro-interface
;; transformers : phase-store

(define (make-host-module path lang transformers)
  (define names (sort (hash-keys transformers) symbol<?))
  (define exports
    (for/list ([name (in-list names)])
      (define hn (make-module-hname 'macro path phase-runtime name name))
      (macro-export name 'transformer hn phase-runtime 'defined)))
  (define store
    (for/fold ([store empty-phase-store]) ([name (in-list names)])
      (phase-store-set store
                        (make-module-hname 'macro path phase-runtime name name)
                        (hash-ref transformers name))))
  (host-module path lang
               (assemble-macro-interface path lang exports '())
               store))
