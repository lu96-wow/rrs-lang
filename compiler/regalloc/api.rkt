#lang racket/base

;; 层门面：regalloc/（通用 alloc-node + 图着色）
;;
;; MIR 分配在 mir/allocate 中消费这些原语。

(provide (all-from-out "color.rkt")
         (all-from-out "node.rkt"))

(require "color.rkt"
         "node.rkt")
