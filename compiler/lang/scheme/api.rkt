#lang racket/base

;; Scheme language consumer facade.

(provide (all-from-out "datum.rkt")
         (all-from-out "names.rkt")
         (all-from-out "errors.rkt")
         (all-from-out "reader.rkt")
         (all-from-out "declare.rkt")
         (all-from-out "parse.rkt")
         (all-from-out "closure.rkt")
         (all-from-out "lower.rkt")
         (all-from-out "frontend.rkt"))

(require "datum.rkt"
         "names.rkt"
         "errors.rkt"
         "reader.rkt"
         "declare.rkt"
         "parse.rkt"
         "closure.rkt"
         "lower.rkt"
         "frontend.rkt")
