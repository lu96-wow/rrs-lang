#lang racket/base

;; asm-region 编排：validate -> liveness -> allocate。
;;
;; 这是独立原型的入口；接入旧项目时只替换 vasm/elaborate 的 region 部分。

(provide elaborate-region)

(require "model.rkt"
         "validate.rkt"
         "analysis.rkt"
         "regalloc.rkt")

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
