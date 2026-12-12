#lang racket/base

;; 物理寄存器分区（13 §3 / E3 的实现侧单一来源）。
;;
;; 三个集合必须保持可检查的关系：
;;   - 槽 home 与 emitter scratch 不相交：backend 在展开一条 BIR 指令时
;;     会先写 scratch，再读操作数；home 落在 scratch 上会被静默覆盖。
;;   - 槽 home 与 asm-region 的非 fixed 颜色不相交：asm 块内部不经过
;;     slot-regs，非 fixed vreg 的写入不能碰到任何 BIR 槽 home。
;;   - s7-s11 是固定角色寄存器，不进入自动分配。
;;
;; 这些约束以前分散在 regalloc/slot、旧 region 分配和 backend/emit
;; 三处；集中到这里后测试可以直接检查。

(provide slot-home-registers
         asm-region-registers
         machine-registers
         asm-spill-scratch-registers
         emitter-scratch-registers
         fixed-role-registers
         canonical-preg
         register-sets-disjoint?)

;; BIR 槽 home 的可选集合。
;; 不含 t0-t6/a0（emitter scratch），不含 s7-s11（固定角色）。
(define slot-home-registers
  '(x8 x9 x11 x12 x13 x14 x15 x16 x17))

;; asm-region 非 fixed vreg 的可选集合。与 slot-home-registers 不相交；
;; 允许使用 emitter scratch，因为 asm 是直线块，块内没有 emitter 序列。
(define asm-region-registers
  '(x5 x6 x7 x10 x18 x19 x20 x21 x22 x28))

;; 自动分配可用的全部 GPR 分区（槽 home + asm region）。
(define machine-registers
  (append slot-home-registers asm-region-registers))

;; asm vreg 溢出时可用的额外 scratch。实际 scratch 由 asm 局部 spill plan
;; 从“当前指令处空闲的 slot-home/asm-region + 这组寄存器”中动态选择；
;; 若某个 region 用 fixed-reg 钉住了其中之一，分配器会避开。
(define asm-spill-scratch-registers
  '(x29 x30))                           ; t4-t5; t6 留给地址 scratch

;; backend 在展开 BIR 指令时使用的短生命期 scratch。
(define emitter-scratch-registers
  '(x5 x6 x7 x10 x28 x29 x30 x31))     ; t0-t6 + a0

;; s7-s11：sfp/seg/slim/lim/ap，固定角色，不参与自动分配。
(define fixed-role-registers
  '(x23 x24 x25 x26 x27))

(define preg-alias
  (hash 's0 'x8 's1 'x9
        'a1 'x11 'a2 'x12 'a3 'x13 'a4 'x14 'a5 'x15 'a6 'x16 'a7 'x17
        't4 'x29 't5 'x30))

(define (canonical-preg p) (hash-ref preg-alias p p))

(define (register-sets-disjoint? a b)
  (for/and ([x (in-list a)])
    (not (memq x b))))
