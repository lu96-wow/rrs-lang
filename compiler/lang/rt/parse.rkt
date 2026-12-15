#lang racket/base

;; rt parser facade: expanded syntax + declarations -> raw AST (s-exp).
;;
;; The parser performs local binder resolution itself:
;;   * function formals: one local scope for the whole formal list;
;;   * block-level define-var / (define (τ x) ...): names are letrec-bound for
;;     the whole block; initializers run at the declaration position;
;;   * let: SEQUENTIAL binding.  Binding i's initializer sees only bindings
;;     0..i-1; each binding gets its own local scope, so shadowing works and
;;     forward references inside the same let are unbound.
;;
;; Names are resolved through common scope tables to printable hname/key data.
;; AST node types are left #f for the check pass.
;;
;; Implementation groups live in `parse/`:
;;   context.rkt  parse context, type lookup, name resolution
;;   module.rkt   module forms and function bodies
;;   expr.rkt     expressions, blocks, let, places
;;   asm.rkt      inline asm

(provide parse-rt-module
         prim-name?
         prim-arity)

(require "prim.rkt"
         "parse/module.rkt")
