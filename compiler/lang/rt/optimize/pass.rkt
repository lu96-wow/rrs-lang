#lang racket/base

;; Module-level optimization pass.

(provide optimize-rt-module
         optimize-module)

(require racket/list
         "../datum.rkt"
         "const-fun.rkt"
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

(define (optimize-rt-module m [decls-or-structs #f]
                            #:const-funs [external-const-funs #f])
  (define structs (structs-of decls-or-structs))
  ;; Module globals are intentionally left untouched: non-static initializers
  ;; are lowered through #%image-init, and turning a computed initializer into
  ;; a static literal changes that module-level boundary.
  (define globals (rt-module-globals m))
  (define path (rt-module-path m))
  (define initial-table (make-hash))
  (merge-constant-funs! initial-table external-const-funs)
  ;; Fold calls to constant functions to literals.  Discovering a new constant
  ;; function can make callers constant too, so iterate to a fixed point.
  (let loop ([const-funs initial-table]
             [funs (rt-module-funs m)])
    (define funs*
      (for/list ([tf (in-list funs)])
        (make-typed-fun (typed-fun-label tf) (typed-fun-name tf)
                        (typed-fun-formals tf) (typed-fun-ret tf)
                        (optimize-expr (typed-fun-body tf) structs '() #f
                                       const-funs)
                        (typed-fun-src tf))))
    (define own (collect-constant-funs (make-rt-module path globals funs*)))
    (define next (make-hash))
    (merge-constant-funs! next const-funs)
    (merge-constant-funs! next own)
    (if (= (hash-count next) (hash-count const-funs))
        (make-rt-module path globals funs*)
        (loop next funs*))))

(define optimize-module optimize-rt-module)
