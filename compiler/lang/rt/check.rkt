#lang racket/base

;; rt check: raw AST -> typed AST.
;;
;; The checker resolves all expression types to concrete frontend types.
;; Integer literals start as fresh integer type variables; constraints unify
;; them; unresolved variables default to s64.  No implicit conversions.
;;
;; `let` is sequential: each binding's initializer is checked before the
;; binding enters the type environment.
;;
;; Block-level define-var declarations are letrec-scoped: their names enter
;; the block environment before checking the block's expressions.
;;
;; Diagnostics are returned as data; structural errors stop at the first
;; error via the pass boundary.
;;
;; Implementation groups live in `check/`:
;;   state.rkt     type variables, checker context, declaration indexes
;;   unify.rkt     unification, joins, expectations, final resolution
;;   expr.rkt      expressions, places, asm
;;   prim.rkt      primitive type rules and conversions
;;   finalize.rkt  typed-AST finalization and literal ranges
;;   error.rkt     shared checker failure macro

(provide check-rt-module
         check-type-equal?)

(require racket/list
         "../../common/api.rkt"
         "datum.rkt"
         "errors.rkt"
         "check/state.rkt"
         "check/unify.rkt"
         "check/expr.rkt"
         "check/finalize.rkt")

;; ---------------------------------------------------------------------------
;; module

(define (check-rt-module raw-module decls)
  (with-rt-diagnostics
   (lambda ()
     (define path (rt-module-path raw-module))
     (define new-consts
       (for/list ([cd (in-list (rt-module-consts raw-module))])
         (define st (make-tc))
         (define c (build-cctx decls st))
         (define init (rt-const-init cd))
         (define checked-init (check-expr c init))
         (unify! (rt-const-type cd) (expr-type checked-init) st
                 'rt-check init (expr-src checked-init))
         (define init* (finalize-expr checked-init st))
         (check-literal-ranges! init* st)
         (make-rt-const (rt-const-key cd) (rt-const-name cd)
                        (rt-const-type cd) init*)))
     (define new-globals
       (for/list ([gd (in-list (rt-module-globals raw-module))])
         (define st (make-tc))
         (define c (build-cctx decls st))
         (define init (rt-global-init gd))
         (define checked-init
           (and init (check-expr c init)))
         (when checked-init
           (unify! (rt-global-type gd) (expr-type checked-init) st
                   'rt-check init (expr-src checked-init)))
         (define checked-init*
           (and checked-init
                (let ([e* (finalize-expr checked-init st)])
                  (check-literal-ranges! e* st)
                  e*)))
         (make-rt-global (rt-global-key gd) (rt-global-label gd)
                         (rt-global-type gd) checked-init*)))
     (define new-funs
       (for/list ([tf (in-list (rt-module-funs raw-module))])
         (define st (make-tc))
         (define c (build-cctx decls st (typed-fun-ret tf)))
         (for ([f (in-list (typed-fun-formals tf))])
           (env-add! c (typed-formal-key f) (typed-formal-type f)))
         (define body (check-expr c (typed-fun-body tf)))
         (unify! (typed-fun-ret tf) (expr-type body) st
                 'rt-check (typed-fun-body tf) (typed-fun-src tf))
         (define body* (finalize-expr body st))
         (check-literal-ranges! body* st)
         (make-typed-fun (typed-fun-label tf) (typed-fun-name tf)
                         (typed-fun-formals tf) (typed-fun-ret tf)
                         body* (typed-fun-src tf))))
     (values (make-rt-module path new-globals new-funs new-consts) '()))))
