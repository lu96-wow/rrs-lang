#lang racket/base

;; Layer 1 reader/macro facets + deterministic views.

(current-check-handler (lambda (ci) (error (format "check failed: ~a" ci))))

(require rackunit
         racket/list
         (prefix-in ci: "../../core/info/api.rkt")
         (prefix-in cm: "../../core/module.rkt")
         (prefix-in cs: "../../core/syntax.rkt")
         "../../driver/session.rkt"
         "../../frontend/reader/rt.rkt"
         "../../frontend/macro/shared.rkt")

(define reader-facets
  '(source/unit module/header module/draft module/protocol-forms
    module/deps syntax/tree))
(define macro-facets
  '(module/expanded-syntax binding/scope macro/definitions macro/interface
    module/protocol module/graph expansion/order))

(define src
  #<<EOF
(module m rt
  (define-syntax twice (syntax-rules () ((_ x) (+ x x))))
  (define (s64 base) 3)
  (define (main) s64 (return (twice base)))
  (provide main))
EOF
  )

(define session (make-compile-session))
(define store (session-store session))
(define registry (session-registry session))

(define (check-view entity facet)
  (unless (ci:store-has? store entity facet)
    (error 'reader-macro-test "missing facet ~a for ~s"
           facet (ci:entity-id->datum entity)))
  (define sexp1 (ci:render-view-datum store entity facet 'sexp #:registry registry))
  (define sexp2 (ci:render-view-datum store entity facet 'sexp #:registry registry))
  (define sum1 (ci:render-view-datum store entity facet 'summary #:registry registry))
  (define sum2 (ci:render-view-datum store entity facet 'summary #:registry registry))
  (check-equal? sexp1 sexp2)
  (check-equal? sum1 sum2)
  (check-equal? (car sexp1) 'view)
  (check-equal? (list-ref sexp1 1) 'sexp)
  (check-equal? (list-ref sum1 1) 'summary))

;; ---------------------------------------------------------------------------
;; reader

(register-reader-facets! session)
(define sid (ci:path-source-id "frontend-test.rt"))
(define su (ci:make-source-unit sid 'rt src "frontend-test.rt"))
(define-values (module-ids entry-id)
  (read-rt-source! session su))
(check-true (pair? module-ids))
(check-true (ci:module-id? entry-id))
(check-equal? (ci:module-id-path entry-id) 'm)

(check-view sid 'source/unit)
(for ([facet (in-list reader-facets)])
  (when (ci:store-has? store entry-id facet)
    (check-view entry-id facet)))
(check-true (ci:store-has? store entry-id 'module/header))
(check-true (ci:store-has? store entry-id 'module/draft))
(check-true (ci:store-has? store entry-id 'module/deps))
(check-true (ci:store-has? store entry-id 'syntax/tree))
(define tree (ci:store-get store entry-id 'syntax/tree))
(check-true (pair? (cs:syntax-tree-root-ids tree)))
(for ([rid (in-list (cs:syntax-tree-root-ids tree))])
  (define node (cs:syntax-tree-ref tree rid))
  (check-true (ci:srcloc? (cs:syntax-node-srcloc node))))

;; ---------------------------------------------------------------------------
;; macro

(register-macro-facets! session)
(define-values (expanded-mids expansion-order)
  (expand-rt-program! session module-ids #:entry-module entry-id))
(check-true (pair? expanded-mids))
(check-true (pair? expansion-order))
(check-true (and (member entry-id expanded-mids) #t))
(check-true (ci:store-has? store entry-id 'module/expanded-syntax))
(check-true (ci:store-has? store entry-id 'binding/scope))
(check-true (ci:store-has? store entry-id 'macro/definitions))
(check-true (ci:store-has? store entry-id 'macro/interface))
(check-true (ci:store-has? store entry-id 'module/protocol))
(check-true (ci:store-has? store entry-id 'module/graph))
(check-true (ci:store-has? store entry-id 'expansion/order))
(define defs (ci:store-get store entry-id 'macro/definitions))
(check-true (pair? defs))
(define expanded (ci:store-get store entry-id 'module/expanded-syntax))
(check-true (pair? (cm:expanded-module-form-ids expanded)))
(define graph (ci:store-get store entry-id 'module/graph))
(check-true (pair? (cm:module-graph-nodes graph)))

(for ([mid (in-list expanded-mids)])
  (for ([facet (in-list macro-facets)])
    (when (ci:store-has? store mid facet)
      (check-view mid facet))))

(printf "tests/frontend/reader-macro: ok\n")
