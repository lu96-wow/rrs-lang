#lang racket/base

;; rt language frontend: macro-module -> checked struct AST.
;;
;; AST structs live in ast.rkt, parsing in parse.rkt, and static type checking
;; in check.rkt.  This facade preserves the public frontend API.

(provide
 (all-from-out "ast.rkt")
 parse-rt-program parse-rt-program/diags
 parse-rt-module parse-rt-module/diags
 rt-program->datum rt-function->datum rt-expr->datum)

(require racket/list
         "../../common/api.rkt"
         "../../common/diagnostics.rkt"
         "../../macro/model.rkt"
         "ast.rkt"
         "parse.rkt"
         "check.rkt")

(define (parse-rt-module/diags module)
  (define-values (raw pdiags) (parse-rt-module/raw module))
  (if (not raw)
      (values #f pdiags)
      (let-values ([(typed cdiags) (check-rt-program raw)])
        (values typed (append pdiags cdiags)))))

(define (parse-rt-program/diags modules entry-path)
  (define-values (raw pdiags) (parse-rt-program/raw modules entry-path))
  (if (not raw)
      (values #f pdiags)
      (let-values ([(typed cdiags) (check-rt-program raw)])
        (values typed (append pdiags cdiags)))))

;; Compatibility boundary: return the typed program or raise structured
;; diagnostics.  The driver/CLI can use the /diags variants directly.
(define (parse-rt-module module)
  (define-values (typed diags) (parse-rt-module/diags module))
  (when (pair? diags) (raise-diagnostics! diags))
  typed)

(define (parse-rt-program modules entry-path)
  (define-values (typed diags) (parse-rt-program/diags modules entry-path))
  (when (pair? diags) (raise-diagnostics! diags))
  typed)
