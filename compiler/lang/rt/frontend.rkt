#lang racket/base

;; rt language frontend: macro-module -> checked struct AST.
;;
;; AST structs live in ast.rkt, parsing in parse.rkt, and static type checking
;; in check.rkt.  This facade preserves the public frontend API.

(provide
 (all-from-out "ast.rkt")
 parse-rt-program parse-rt-module
 rt-program->datum rt-function->datum rt-expr->datum)

(require racket/list
         "../../common/api.rkt"
         "../../macro/model.rkt"
         "ast.rkt"
         "parse.rkt"
         "check.rkt")

(define (parse-rt-module module)
  (check-rt-program (parse-rt-module/raw module)))

(define (parse-rt-program modules entry-path)
  (check-rt-program (parse-rt-program/raw modules entry-path)))
