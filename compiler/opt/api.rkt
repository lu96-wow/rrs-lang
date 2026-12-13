#lang racket/base

;; 层门面：opt/（MIR 级优化）
;;
;; 设计见 design/notes/optimize.md。边界：只依赖 common/types/core/mir，
;; 不认识 BIR 语法，也不认识 backend。

(provide (all-from-out "mir-opt.rkt")
         (all-from-out "mir-fold.rkt")
         (all-from-out "mir-copy.rkt")
         (all-from-out "mir-dce.rkt"))

(require "mir-opt.rkt"
         "mir-fold.rkt"
         "mir-copy.rkt"
         "mir-dce.rkt")
