#lang racket/base

;; 层门面：asm-region/（region 模型、校验、prepare）
;;
;; 分配/native 化已统一到 MIR：asm-region 只产出 checked region，
;; 由 mir/select 降成 MIR。

(provide (all-from-out "region-model.rkt")
         (all-from-out "validate.rkt")
         (all-from-out "prepare.rkt"))

(require "region-model.rkt"
         "validate.rkt"
         "prepare.rkt")
