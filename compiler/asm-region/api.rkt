#lang racket/base

;; 层门面：asm-region/（region 局部作用域、校验、分配与 lower）
;;
;; vasm 已并入 lower.rkt；对外只暴露这一个边界。

(provide (all-from-out "region-model.rkt")
         (all-from-out "validate.rkt")
         (all-from-out "elaborate.rkt")
         (all-from-out "prepare.rkt")
         (all-from-out "lower.rkt"))

(require "region-model.rkt"
         "validate.rkt"
         "elaborate.rkt"
         "prepare.rkt"
         "lower.rkt")
