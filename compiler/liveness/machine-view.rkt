#lang racket/base

;; machine：BIR 之上的机器视图。
;;
;; 目标：
;;   - 不同阶段共享一个确定性的扁平位置（SlotIndex）；
;;   - 基本块、指令、use/def/clobber 都能映射到位置；
;;   - live interval 是分配单位，函数只是分析容器。
;;
;; 这一层不改变 BIR；它把 BIR 块/指令加上位置信息，供 liveness、
;; interval 和最终 offset 映射使用。

(provide (struct-out minstr)
         (struct-out mblock)
         (struct-out mfunc)
         (struct-out mliveness)
         (struct-out live-interval)
         (struct-out mevent))

;; kind : 'bir | 'term | 'asm | 'asm-start | 'asm-sub | 'asm-end
;; src  : source | #f（从 BIR 指令复制）
(struct minstr (pos block datum kind uses defs clobbers src) #:transparent)

;; BIR 指令之外的额外 machine 事件（当前由 asm-region/events 提供）。
;; linearize 只消费这份纯数据，不依赖 asm 语法模型。
(struct mevent (kind datum uses defs clobbers src) #:transparent)

;; instrs 包含该块的所有指令和终结指令（如果存在）。
(struct mblock (label start end instrs succs) #:transparent)

;; positions : vector pos -> minstr
(struct mfunc (code blocks positions) #:transparent)

;; live-before / live-after : vector pos -> hash slot -> #t
(struct mliveness (live-in live-out live-before live-after) #:transparent)

;; ranges : (listof (cons start end))，inclusive。
(struct live-interval (slot ranges) #:transparent)
