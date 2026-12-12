#lang racket/base

;; 层门面：asm-region/
;;
;; 负责 asm region 模型、校验、prepare、machine events、统一分配编排和 lower。

(provide (all-from-out "region-model.rkt")
         (all-from-out "validate.rkt")
         (all-from-out "prepare.rkt")
         (all-from-out "events.rkt")
         (all-from-out "result.rkt")
         (all-from-out "allocate.rkt")
         (all-from-out "lower.rkt"))

(require "region-model.rkt"
         "validate.rkt"
         "prepare.rkt"
         "events.rkt"
         "result.rkt"
         "allocate.rkt"
         "lower.rkt")
