#lang racket/base

;; 层门面：lang/asm（asm module 消费者）

(provide (all-from-out "asm-module.rkt")
         (all-from-out "parse.rkt"))

(require "asm-module.rkt"
         "parse.rkt")
