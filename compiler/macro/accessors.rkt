#lang racket/base

;; Convenience accessors over macro-program / macro-module.
;; They keep tests and transitional callers readable without exposing the
;; underlying field order everywhere.

(provide program-module
         program-module-graph
         module-syntax
         module-scope
         program-phase-store
         module-definitions
         module-bindings
         module-import-bindings
         module-iface)

(require racket/list
         "model.rkt")

(define (program-module p path)
  (define entry (assoc path (macro-program-modules p)))
  (and entry (cadr entry)))

(define (program-module-graph p) (macro-program-module-graph p))

(define (module-syntax m) (macro-module-syntax m))
(define (module-scope m) (macro-module-scope m))
(define (program-phase-store p) (macro-program-phase-store p))
(define (module-definitions m) (macro-module-definitions m))
(define (module-bindings m)
  (for/list ([b (in-list (macro-module-bindings m))]
             #:unless (eq? (macro-binding-origin b) 'imported))
    b))
(define (module-import-bindings m)
  (for/list ([b (in-list (macro-module-bindings m))]
             #:when (eq? (macro-binding-origin b) 'imported))
    b))
(define (module-iface m) (macro-module-interface m))
