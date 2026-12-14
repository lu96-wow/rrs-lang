#lang racket/base

;; rt frontend orchestration:
;;
;;   macro-module
;;     -> declare   rt-declarations
;;     -> parse     raw rt-module (AST types #f)
;;     -> check     typed rt-module (all types concrete)
;;     -> storage   storage-plan-module
;;     -> lower     core IR (through lower-typed-module)
;;
;; This is deliberately not wired into driver/backend yet.  Every stage is a
;; pure data pass; the analysis result keeps all intermediate s-exp data.

(provide analyze-rt-module
         compile-rt-module)

(require racket/list
         "../../common/diagnostic.rkt"
         "../../macro/api.rkt"
         "declare.rkt"
         "parse.rkt"
         "check.rkt"
         "storage.rkt"
         "lower.rkt")

(define (rt-analysis decls raw typed plan core)
  (list 'rt-analysis
        (list 'declarations decls)
        (list 'raw-module raw)
        (list 'typed-module typed)
        (list 'storage-plan plan)
        (list 'core-module core)))

(define (analyze-rt-module mm #:imports [imports '()])
  (define-values (decls d1) (declare-rt-module mm #:imports imports))
  (cond
    [(pair? d1) (values #f d1)]
    [else
     (define-values (raw d2) (parse-rt-module mm decls))
     (cond
       [(pair? d2) (values #f d2)]
       [else
        (define-values (typed d3) (check-rt-module raw decls))
        (cond
          [(pair? d3) (values #f d3)]
          [else
           (define-values (plan d4) (plan-rt-module typed))
           (cond
             [(pair? d4) (values #f d4)]
             [else
              (define-values (core d5) (lower-typed-module typed decls plan))
              (values (rt-analysis decls raw typed plan core) d5)])])])]))

(define (compile-rt-module mm #:imports [imports '()])
  (define-values (analysis diags) (analyze-rt-module mm #:imports imports))
  (if analysis
      (values (car (cdr (assq 'core-module (cdr analysis)))) diags)
      (values #f diags)))
