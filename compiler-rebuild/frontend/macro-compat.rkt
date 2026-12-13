#lang racket/base

;; Compatibility accessors over macro-program / macro-module.
;; These names let tests and transitional callers keep the old vocabulary
;; while production data is already macro-only.

(provide program-module
         program-module-graph
         module-syntax
         module-scope
         program-phase1-store
         module-definitions
         module-bindings
         module-import-bindings
         module-iface)

(require racket/list
         "macro-model.rkt")

(define (program-module p path)
  (hash-ref (macro-program-modules p) path #f))

(define (program-module-graph p) (macro-program-module-graph p))

(define (module-syntax m) (macro-module-syntax m))
(define (module-scope m) (macro-module-scope m))
(define (program-phase1-store p) (macro-program-phase1-store p))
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
