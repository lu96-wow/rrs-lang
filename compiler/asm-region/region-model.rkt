#lang racket/base

;; asm-region：内嵌 asm 的局部作用域模型。
;;
;; 目标：
;;   - 一个 (asm ...) = 一个 region；
;;   - region 内的 vreg 只在本 region 内存在；
;;   - 不同 region 不共享 vreg、不共享 fixed 约束、不共享颜色保留；
;;   - 跨 region 的值必须走 rt 槽 / let 变量，而不是隐藏的 temp。
;;
;; 模型只依赖纯数据；由 lower.rkt 接入 BIR。

(provide (struct-out ar-bind)
         (struct-out ar-fixed)
         (struct-out ar-region)
         (struct-out ar-instr)
         (struct-out ar-checked-region)
         (struct-out asm-vreg))

;; asm vreg 在统一分配图中的身份。asm-id 由接入层给出（函数/块/指令位置），
;; name 是 region 内部的 bind 名字；不同 asm region 的同名 vreg 身份不同。
(struct asm-vreg (asm-id name) #:transparent)

;; mode : 'in | 'out | 'inout | 'temp
;; source : 由接入层解释的边界键；temp 为 #f
(struct ar-bind (name mode source type) #:transparent)

;; 物理寄存器约束是 region 级声明，不在指令流里。
(struct ar-fixed (name preg) #:transparent)

;; 原始 region：instrs 是 (listof asm-instr)，datum 未解析。
(struct ar-region (id binds fixed effects instrs src) #:transparent)

;; 校验后的指令：reads/writes 仍是 region 内身份；physical 写在 liveness 层处理。
;; src 来自对应的 raw asm-instr，用于逐条 native 指令的 source listing。
(struct ar-instr (datum reads writes required src) #:transparent)

;; 校验后的 region。
(struct ar-checked-region
  (id binds fixed effects instrs end-live)
  #:transparent)
