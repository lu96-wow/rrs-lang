#lang racket/base

;; rt typed AST + storage-plan -> core IR.
;;
;; Main lowering path: scalar values, let/begin/if/when/while/return, direct
;; calls and tailcalls, lambda-ptr/call-ptr, primitives, scalar globals, places,
;; aggregates, and inline asm.
;;
;; Implementation groups live in `lower/`:
;;   state.rkt   lctx/lstate, plan binding, block/instruction emission helpers
;;   expr.rkt    expressions, places, control flow, calls
;;   prim.rkt    primitive lowering
;;   asm.rkt     inline asm binding/fixed/effects lowering
;;   module.rkt  function/module entry points and global initializers

(provide lower-fun
         lower-fun*
         lower-module
         lower-typed-module
         lower-place-address)

(require "lower/module.rkt"
         "lower/expr.rkt")
