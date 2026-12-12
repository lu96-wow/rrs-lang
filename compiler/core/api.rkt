#lang racket/base

;; 层门面：core/（BIR、帧/槽、BIR CFG、verify）
;;
;; 不 re-export common/types/regalloc。

(provide (all-from-out "bir.rkt")
         (all-from-out "machine.rkt")
         (all-from-out "frame.rkt")
         (all-from-out "bir-cfg.rkt")
         (all-from-out "verify.rkt"))

(require "bir.rkt"
         "machine.rkt"
         "frame.rkt"
         "bir-cfg.rkt"
         "verify.rkt")
