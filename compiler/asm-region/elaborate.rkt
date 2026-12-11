#lang racket/base

;; asm-region 编排：validate -> liveness -> allocate。
;;
;; 编排入口：validate -> region liveness -> region allocate；lower.rkt 负责 i-asm 接入。

(provide elaborate-region)

(require "region-model.rkt"
         "validate.rkt"
         "../liveness/region-liveness.rkt"
         "../regalloc/region-alloc.rkt")

(define (elaborate-region r
                          #:effects [effect-fn default-effect-tags]
                          #:physical-register? [physical-register? (lambda (_x) #f)]
                          #:normalize-preg [normalize values]
                          #:available [available default-available-registers])
  (define cr (validate-region r
                              #:effects effect-fn
                              #:physical-register? physical-register?
                              #:normalize-preg normalize))
  (define lv (region-liveness cr
                              #:physical-register? physical-register?
                              #:normalize-preg normalize))
  (allocate-region cr lv
                   #:available available
                   #:normalize-preg normalize))
