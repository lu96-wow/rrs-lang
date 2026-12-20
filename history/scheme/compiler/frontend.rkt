#lang racket/base

;; Scheme frontend facade: macro-module -> declarations -> raw -> core IR.
;;
;; Per-module pass order:
;;   declare.rkt : module value/type bindings, record type codes, globals
;;   parse.rkt   : resolve names -> printable raw scheme AST
;;   lower.rkt   : raw AST -> scheme core IR

(provide prepare-scheme-module
         analyze-scheme-module
         compile-scheme-module)

(require racket/list
         "../../rt/compiler/common/api.rkt"
         "../../rt/compiler/common/diagnostic.rkt"
         "../../rt/compiler/macro/model.rkt"
         "datum.rkt"
         "declare.rkt"
         "parse.rkt"
         "lower.rkt")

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
                               #:type-code-start [type-code-start 32]
                               #:boundaries [boundaries '()]
                               #:fun-value-labels [fun-value-labels #f])
  (define-values (decls raw pdiags)
    (prepare-scheme-module macro-module
                           #:imports imports
                           #:scope-world scope-world
                           #:type-code-start type-code-start))
  (cond
    [(pair? pdiags) (values #f pdiags)]
    [else
     (define-values (core ldiags)
       (lower-scheme-module raw
                            #:boundaries boundaries
                            #:fun-value-labels fun-value-labels))
     (cond
       [(pair? ldiags) (values #f ldiags)]
       [else
        (values (make-s-analysis decls raw core
                                 (scheme-declarations-entry decls))
                '())])]))

(define (compile-scheme-module macro-module
                               #:imports [imports '()]
                               #:scope-world [scope-world (make-scope-world)]
                               #:type-code-start [type-code-start 32]
                               #:boundaries [boundaries '()]
                               #:fun-value-labels [fun-value-labels #f])
  (define-values (analysis diags)
    (analyze-scheme-module macro-module
                           #:imports imports
                           #:scope-world scope-world
                           #:type-code-start type-code-start
                           #:boundaries boundaries
                           #:fun-value-labels fun-value-labels))
  (if (pair? diags)
      (values #f diags)
      (values (s-analysis-core analysis) diags)))
