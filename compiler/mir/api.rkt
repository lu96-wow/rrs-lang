#lang racket/base

;; 层门面：mir/
;;
;; MIR 数据、校验、select、liveness、RA/spill、ABI、finalize、emit。

(provide (all-from-out "boot-labels.rkt")
         (all-from-out "mir.rkt")
         (all-from-out "verify.rkt")
         (all-from-out "select.rkt")
         (all-from-out "liveness.rkt")
         (all-from-out "barrier.rkt")
         (all-from-out "materialize.rkt")
         (all-from-out "allocate.rkt")
         (all-from-out "abi.rkt")
         (all-from-out "emit.rkt"))

(require "boot-labels.rkt"
         "mir.rkt"
         "verify.rkt"
         "select.rkt"
         "liveness.rkt"
         "barrier.rkt"
         "materialize.rkt"
         "allocate.rkt"
         "abi.rkt"
         "emit.rkt")
