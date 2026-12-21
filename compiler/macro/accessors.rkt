#lang racket/base

;; Convenience accessors over macro-program / macro-module.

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
         racket/vector
         "../common/api.rkt"
         "model.rkt")

(define (program-module p path)
  (macro-program-module p path))

(define (program-module-graph p) (macro-program-module-graph p))

(define (module-syntax m) (macro-module-syntax m))
(define (module-scope m) (macro-module-scope m))
(define (program-phase-store p) (macro-program-phase-store p))
(define (module-definitions m) (macro-module-definitions m))

(define (module-bindings m)
  (for/list ([b (in-vector (macro-module-bindings m))]
             #:unless (eq? (macro-binding-origin b) 'imported))
    b))

(define (module-import-bindings m)
  (for/list ([b (in-vector (macro-module-bindings m))]
             #:when (eq? (macro-binding-origin b) 'imported))
    b))

(define (module-iface m) (macro-module-interface m))
