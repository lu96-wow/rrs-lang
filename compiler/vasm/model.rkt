#lang racket/base

;; vasm 数据模型（0011 §5.6）
;;
;; asm block 是静态直线块：没有 label/branch/call。
;; vreg 是函数级身份；bind 的 in/out/inout 映射到 BIR 槽，temp 只在 asm 内使用。

(provide (struct-out vreg)
         (struct-out vbind)
         (struct-out vinstr)
         (struct-out vblock))

(struct vreg (name type) #:transparent)
(struct vbind (vreg mode source) #:transparent)
;; mode   : 'in | 'out | 'inout | 'temp
;; source : BIR key（in/out/inout）或 #f（temp）
(struct vinstr (instr reads writes) #:transparent)
(struct vblock (vregs binds effects instrs fixed) #:transparent)
;; vregs  : hash name -> vreg
;; instrs : 已校验的直线指令（不含 fixed-reg 伪指令）
;; fixed  : hash vreg-name -> physical-reg
