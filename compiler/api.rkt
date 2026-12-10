#lang racket/base

;; 编译器唯一对外入口（14 §1 P3）。
;;
;;   scheme profile: compile-source / compile-file
;;   rt     profile: compile-rt-source / compile-rt-file
;; 阶段 3 之后由 driver/flow.rkt 统一成一条 `compile`。

(provide (all-from-out "driver/api.rkt"))

(require "driver/api.rkt")
