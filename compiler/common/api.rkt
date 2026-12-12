#lang racket/base

;; 层门面：common/（无阶段语义的底座）
;;
;; 只放跨阶段存在、但不携带阶段语义的东西：
;; syntax/scope/key/source/module-form、hash、图容器与可达性、物理寄存器常量。
;; 类型在 types/，BIR/frame 在 core/，着色在 regalloc/。

(provide (all-from-out "syntax.rkt")
         (all-from-out "source.rkt")
         (all-from-out "scope.rkt")
         (all-from-out "hname.rkt")
         (all-from-out "module-form.rkt")
         (all-from-out "key.rkt")
         (all-from-out "hash.rkt")
         (all-from-out "graph.rkt")
         (all-from-out "registers.rkt"))

(require "syntax.rkt"
         "source.rkt"
         "scope.rkt"
         "hname.rkt"
         "module-form.rkt"
         "key.rkt"
         "hash.rkt"
         "graph.rkt"
         "registers.rkt")
