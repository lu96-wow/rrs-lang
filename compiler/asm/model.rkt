#lang racket/base

;; asm module 的规范数据（扁平 code section）
;;
;; asm 不产生 data、不产生 code-desc、没有函数/帧/参数。
;; parse 之后只保留 label 和已解析的指令流。

(provide (struct-out asm-block)
         (struct-out asm-module))

(struct asm-block (label instrs) #:transparent)
;; label  : label-chain（含 module path）
;; instrs : (listof datum)，riscv-compiler 直接接受的指令/伪指令

(struct asm-module (path exports blocks) #:transparent)
;; path    : (listof symbol)，已规范化
;; exports : hash name -> label-chain
;; blocks  : (listof asm-block)，源码顺序
