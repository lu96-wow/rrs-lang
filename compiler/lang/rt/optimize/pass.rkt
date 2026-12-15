#lang racket/base

;; Module-level optimization pass.

(provide optimize-rt-module
         optimize-module)

(require racket/list
         "../datum.rkt"
         "expr.rkt")

;; ---------------------------------------------------------------------------
;; module

(define (structs-of decls-or-structs)
  (cond
    [(not decls-or-structs) '()]
    [(and (pair? decls-or-structs)
          (eq? (car decls-or-structs) 'rt-declarations))
     (rt-declarations-structs decls-or-structs)]
    [(list? decls-or-structs) decls-or-structs]
    [else '()]))

(define (optimize-rt-module m [decls-or-structs #f])
  (define structs (structs-of decls-or-structs))
  ;; Module globals are intentionally left untouched: non-static initializers
  ;; are lowered through #%image-init, and turning a computed initializer into
  ;; a static literal changes that module-level boundary.
  (define globals (rt-module-globals m))
  (define funs
    (for/list ([tf (in-list (rt-module-funs m))])
      (make-typed-fun (typed-fun-label tf) (typed-fun-name tf)
                      (typed-fun-formals tf) (typed-fun-ret tf)
                      (optimize-expr (typed-fun-body tf) structs '())
                      (typed-fun-src tf))))
  (make-rt-module (rt-module-path m) globals funs))

(define optimize-module optimize-rt-module)
