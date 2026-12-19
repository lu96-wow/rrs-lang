#lang racket/base

;; Module-level optimization pass.

(provide optimize-rt-module
         optimize-module)

(require racket/list
         "../datum.rkt"
         "const-fun.rkt"
         "const-value.rkt"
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

;; Returns (values typed-module diagnostics).  Module global initializers do
;; not run the general optimizer, preserving the existing #%image-init
;; boundary; they only receive compile-time constant substitution.
(define (optimize-rt-module m [decls-or-structs #f]
                            #:const-funs [external-const-funs #f]
                            #:const-values [external-const-values #f])
  (define structs (structs-of decls-or-structs))
  (define path (rt-module-path m))
  (define-values (values-hash consts const-diags)
    (resolve-constant-values m structs external-const-values))
  (if (pair? const-diags)
      (values #f const-diags)
      (let* ([const-env (constant-values-env values-hash)]
             [initial-table (make-hash)]
             [globals
              (for/list ([gd (in-list (rt-module-globals m))])
                (define init (rt-global-init gd))
                (define init*
                  (and init
                       (optimize-expr init structs const-env #f #f #f)))
                (make-rt-global (rt-global-key gd) (rt-global-label gd)
                                (rt-global-type gd) init*))])
        (merge-constant-funs! initial-table external-const-funs)
        ;; Fold calls to constant functions to literals.  Discovering a new
        ;; constant function can make callers constant too, so iterate to a
        ;; fixed point.
        (let loop ([const-funs initial-table]
                   [funs (rt-module-funs m)])
          (define funs*
            (for/list ([tf (in-list funs)])
              (make-typed-fun (typed-fun-label tf) (typed-fun-name tf)
                              (typed-fun-formals tf) (typed-fun-ret tf)
                              (optimize-expr (typed-fun-body tf) structs
                                             const-env #f const-funs #t)
                              (typed-fun-src tf))))
          (define own
            (collect-constant-funs (make-rt-module path globals funs* consts)))
          (define next (make-hash))
          (merge-constant-funs! next const-funs)
          (merge-constant-funs! next own)
          (if (= (hash-count next) (hash-count const-funs))
              (values (make-rt-module path globals funs* consts) '())
              (loop next funs*))))))

(define optimize-module optimize-rt-module)
