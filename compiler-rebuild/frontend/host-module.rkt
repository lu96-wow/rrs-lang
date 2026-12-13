#lang racket/base

;; Host modules: compiler-provided modules whose macro implementations are
;; Racket procedures.
;;
;; They are ordinary modules from the expander's point of view: they have a
;; module-interface and a phase1-store.  The language reader injects a normal
;; `(require rt-syntax)`; the program expander resolves the path through an
;; explicit host-module table.  There is no per-language prelude table.

(provide (struct-out host-module)
         make-host-module)

(require racket/list
         racket/match
         "../common/api.rkt"
         "model.rkt"
         "interface.rkt"
         "phase1-store.rkt")

(struct host-module (path lang interface transformers) #:transparent)
;; path         : module-path
;; lang         : symbol
;; interface    : module-interface
;; transformers : phase1-store

;; transformers : hash[symbol -> procedure]
;;
;; Macro hnames are `(module-ref path 0 name)`, so re-exporting a host macro
;; keeps the same identity, exactly like a source module.
(define (make-host-module path lang transformers)
  (define names (sort (hash-keys transformers) symbol<?))
  (define exports
    (for/list ([name (in-list names)])
      (define hn (make-module-hname 'macro path 0 name name))
      (export-event name 'macro hn 0 'macro (macro-type 0) 'defined)))
  (define store
    (for/fold ([store empty-phase1-store]) ([name (in-list names)])
      (phase1-store-set store
                        (make-module-hname 'macro path 0 name name)
                        (hash-ref transformers name))))
  (host-module path lang
               (assemble-interface path lang exports '())
               store))
