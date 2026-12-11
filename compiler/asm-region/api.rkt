#lang racket/base

;; 层门面：asm-region/（内嵌 asm 的局部作用域 + 局部分配原型）

(provide (all-from-out "model.rkt")
         (all-from-out "validate.rkt")
         (all-from-out "analysis.rkt")
         (all-from-out "regalloc.rkt")
         (all-from-out "elaborate.rkt")
         (all-from-out "adapter.rkt"))

(require "model.rkt"
         "validate.rkt"
         "analysis.rkt"
         "regalloc.rkt"
         "elaborate.rkt"
         "adapter.rkt")
