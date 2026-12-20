#lang racket/base

;; Scheme frontend facade: macro-module -> declarations -> raw -> core IR.
;;
;; Per-module pass order:
;;   declare.rkt : module value/type bindings, record type codes, globals
;;   parse.rkt   : resolve names -> printable raw scheme AST
;;   lower.rkt   : raw AST -> scheme core IR (see lower/* helper modules)
;;
;; Multi-module ordering/import projection/start wrapper live in program.rkt.

(provide analyze-scheme-module
         prepare-scheme-module
         compile-scheme-module)

(require racket/list
         "../../common/api.rkt"
         "../../common/diagnostic.rkt"
         "../../macro/model.rkt"
         "datum.rkt"
         "declare.rkt"
         "parse.rkt"
         "lower.rkt")

;; Frontend phases split so multi-module programs can prepare (declare+parse)
;; every module first, collect program-wide function-value references, then
;; lower with the complete set.
(define (prepare-scheme-module macro-module
                               #:imports [imports '()]
                               #:scope-world [scope-world (make-scope-world)]
                               #:type-code-start [type-code-start 32])
  (define-values (decls diags)
    (declare-scheme-module macro-module
                           #:imports imports
                           #:scope-world scope-world
                           #:type-code-start type-code-start))
  (cond
    [(pair? diags) (values #f #f diags)]
    [else
     (define-values (raw pdiags)
       (parse-scheme-module macro-module decls
                            #:scope-world scope-world))
     (cond
       [(pair? pdiags) (values #f #f pdiags)]
       [else (values decls raw '())])]))

(define (analyze-scheme-module macro-module
                               #:imports [imports '()]
                               #:scope-world [scope-world (make-scope-world)]
                               #:type-code-start [type-code-start 32])
  (define-values (decls raw pdiags)
    (prepare-scheme-module macro-module
                           #:imports imports
                           #:scope-world scope-world
                           #:type-code-start type-code-start))
  (cond
    [(pair? pdiags) (values #f pdiags)]
    [else
     (define-values (core ldiags)
       (lower-scheme-module raw))
     (cond
       [(pair? ldiags) (values #f ldiags)]
       [else
        (values (make-s-analysis decls raw core
                                 (scheme-declarations-entry decls))
                '())])]))

(define (compile-scheme-module macro-module
                               #:imports [imports '()]
                               #:scope-world [scope-world (make-scope-world)]
                               #:type-code-start [type-code-start 32])
  (define-values (analysis diags)
    (analyze-scheme-module macro-module
                           #:imports imports
                           #:scope-world scope-world
                           #:type-code-start type-code-start))
  (if (pair? diags)
      (values #f diags)
      (values (s-analysis-core analysis) diags)))
