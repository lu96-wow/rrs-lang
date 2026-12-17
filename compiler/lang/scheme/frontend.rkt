#lang racket/base

;; Scheme frontend facade: macro-module -> declarations -> raw -> core IR.

(provide analyze-scheme-module
         compile-scheme-module)

(require racket/list
         "../../common/api.rkt"
         "../../common/diagnostic.rkt"
         "../../macro/model.rkt"
         "datum.rkt"
         "declare.rkt"
         "parse.rkt"
         "lower.rkt")

(define (analyze-scheme-module macro-module
                               #:imports [imports '()]
                               #:boundaries [boundaries '()]
                               #:scope-world [scope-world (make-scope-world)])
  (define-values (decls diags)
    (declare-scheme-module macro-module
                           #:imports imports
                           #:scope-world scope-world))
  (cond
    [(pair? diags) (values #f diags)]
    [else
     (define-values (raw pdiags)
       (parse-scheme-module macro-module decls
                            #:scope-world scope-world))
     (cond
       [(pair? pdiags) (values #f pdiags)]
       [else
        (define-values (core ldiags)
          (lower-scheme-module raw #:boundaries boundaries))
        (cond
          [(pair? ldiags) (values #f ldiags)]
          [else
           (values (make-s-analysis decls raw core
                                    (scheme-declarations-entry decls))
                   '())])])]))

(define (compile-scheme-module macro-module
                               #:imports [imports '()]
                               #:boundaries [boundaries '()]
                               #:scope-world [scope-world (make-scope-world)])
  (define-values (analysis diags)
    (analyze-scheme-module macro-module
                           #:imports imports
                           #:boundaries boundaries
                           #:scope-world scope-world))
  (if (pair? diags)
      (values #f diags)
      (values (s-analysis-core analysis) diags)))
