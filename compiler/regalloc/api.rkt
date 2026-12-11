#lang racket/base

;; 层门面：regalloc/（图着色与分配）

(provide (all-from-out "color.rkt")
         (all-from-out "slot.rkt")
         (all-from-out "region-alloc.rkt"))

(require "color.rkt"
         "slot.rkt"
         "region-alloc.rkt")
