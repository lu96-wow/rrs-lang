#lang racket/base

;; Layer 2 lower translator.

(provide register-lower-facets!
         lower-module!)

(require racket/list
         (prefix-in ci: "../../core/info/api.rkt")
         (prefix-in cir: "../../core/ir.rkt")
         (prefix-in old: "../../compat/frontend/datum.rkt")
         (prefix-in legacy-lower: "../../compat/frontend/lower.rkt")
         "../../driver/session.rkt"
         "bridge-data.rkt"
         "views.rkt")

(define (register-lower-facets! session)
  (define store (session-store session))
  (for ([schema
         (list
          (ci:make-facet-schema 'function/core 'function 'one
                                'core-function
                                #:producer 'rt-lower
                                #:views '(sexp summary))
          (ci:make-facet-schema 'global/core 'global 'one
                                'core-global
                                #:producer 'rt-lower
                                #:views '(sexp summary))
          (ci:make-facet-schema 'module/core 'module 'one
                                'core-module-index
                                #:producer 'rt-lower
                                #:views '(sexp summary))
          (ci:make-facet-schema 'program/core-index 'program 'one
                                'program-core-index
                                #:producer 'rt-lower
                                #:views '(sexp summary)))])
    (ci:register-schema! store schema))
  (register-lower-views! session)
  (void))

(define (put-facet! session entity facet value producer)
  (ci:store-put! (session-store session)
                 (ci:info-key entity facet)
                 value
                 #:producer producer))

(define (lower-module! session module-id legacy-optimized-module legacy-decls
                       legacy-plan-module
                       #:entry-function [legacy-entry-function #f]
                       #:image-init? [image-init? #t])
  (define-values (legacy-core-module diags)
    (legacy-lower:lower-typed-module
     legacy-optimized-module
     legacy-decls
     legacy-plan-module
     #:entry-function legacy-entry-function
     #:image-init? image-init?))
  (if (pair? diags)
      (values #f diags)
      (let-values ([(index globals funs)
                    (legacy-core-module->core-parts
                     legacy-core-module
                     module-id
                     legacy-decls
                     #:entry-function legacy-entry-function
                     #:storage-plan-module legacy-plan-module)])
        (for ([pair (in-list funs)])
          (put-facet! session (car pair) 'function/core (cdr pair) 'rt-lower))
        (for ([pair (in-list globals)])
          (put-facet! session (car pair) 'global/core (cdr pair) 'rt-lower))
        (put-facet! session module-id 'module/core index 'rt-lower)
        (values legacy-core-module '()))))
