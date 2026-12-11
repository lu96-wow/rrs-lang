#lang racket/base

;; 层门面：bir/（两 profile 的收敛点，08 §5 / R13）
;;
;; 现在只有 rt 的 lower；阶段 6 加 lower-scheme。
(provide (all-from-out "../common/api.rkt")
         (all-from-out "bir-cfg.rkt")
         (all-from-out "slot-regs.rkt")
         (all-from-out "verify.rkt")
         lower-module
         lower-program)

(require "../common/api.rkt"
         "bir-cfg.rkt"
         "slot-regs.rkt"
         "verify.rkt"
         "lower-rt.rkt")
