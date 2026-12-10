#lang racket/base

;; 层门面：scheme/（syntax → core-expr → core-expr）
(provide (all-from-out "parse.rkt")
         (all-from-out "static.rkt"))

(require "parse.rkt"
         "static.rkt")
