#lang racket/base

;; 组合层门面：driver/
;;
;; driver 只固定阶段顺序、传数据、报错；所有算法在各自边界。

(provide (all-from-out "analyze-program.rkt")
         (all-from-out "compile-program.rkt")
         (all-from-out "compile-image.rkt"))

(require "analyze-program.rkt"
         "compile-program.rkt"
         "compile-image.rkt")
