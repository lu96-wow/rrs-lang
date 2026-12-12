#lang racket/base

;; asm-region 分配结果。所有字段在分配结束时一次构造成完整值；
;; 不存在“有 colors 没 plans”或“已 lower 还带 colors”的中间对象。

(provide (struct-out asm-allocation)
         (struct-out allocated-code)
         (struct-out allocated-module))

(require racket/list
         "../core/api.rkt")

;; colors : hash i-asm -> hash vreg-name -> preg | slot
;; plans  : hash i-asm -> (listof asm-plan-*)
;; 没有 asm 时二者都是空 hash。
(struct asm-allocation (colors plans) #:transparent)

;; code      : BIR code，layout 已包含 asm spill 槽
;; slot-alloc: core/machine 的 slot-allocation
;; asm-alloc : asm-allocation
(struct allocated-code (code slot-alloc asm-alloc) #:transparent)

(struct allocated-module (path globals codes) #:transparent)
