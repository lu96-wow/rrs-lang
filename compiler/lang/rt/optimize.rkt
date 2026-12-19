#lang racket/base

;; rt typed-AST constant folding, constant-function inlining, and immutable
;; let constant propagation.
;;
;; This pass runs after `check` and before `storage`/`lower`.  It folds pure
;; primitive applications whose operands are compile-time literals and whose
;; result fits the expression's checked type.  Tests such as
;; `(= (sizeof S) 8)` therefore become literal booleans.  It also detects
;; constant functions (bodies that unconditionally return a scalar literal)
;; and replaces calls to them with the returned literal, iterating to a fixed
;; point so composed constant functions fold as well.  Constant information is
;; carried across modules by the program analysis order.
;;
;; `lower` then turns a constant `if`/`cond` branch into an unconditional jump
;; instead of emitting a runtime conditional branch; unreachable blocks are
;; pruned as usual.
;;
;; Only side-effect-free primitives are folded.  Ambiguous cases (division by
;; zero, an out-of-range shift count, unknown struct fields) are left alone and
;; lowered normally.
;;
;; Implementation groups live in `optimize/`:
;;   fold.rkt        primitive constant folding
;;   const-fun.rkt   constant-function discovery and call folding
;;   expr.rkt        expression traversal and let constant propagation
;;   pass.rkt        module-level pass

(provide optimize-rt-module
         optimize-module
         optimize-expr
         collect-constant-values
         merge-constant-values!)

(require "optimize/pass.rkt"
         "optimize/expr.rkt"
         "optimize/const-value.rkt")
