#lang racket/base

;; scheme minimal core frontend facade.

(provide (all-from-out "ast.rkt")
         parse-scheme-program parse-scheme-module)

(require "ast.rkt"
         "parse.rkt")
