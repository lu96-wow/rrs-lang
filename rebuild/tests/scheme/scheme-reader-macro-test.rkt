#lang racket/base

;; Layer S1 scheme reader / mixed reader / macro facets and deterministic views.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         (prefix-in ci: "../../core/info/api.rkt")
         (prefix-in cm: "../../core/module.rkt")
         (prefix-in cs: "../../core/syntax.rkt")
         "../../driver/session.rkt"
         "../../scheme/reader.rkt"
         "../../scheme/frontend/macro-layer.rkt")

(define reader-facets
  '(source/unit module/header module/draft module/protocol-forms
    module/deps syntax/tree))

(define macro-facets
  '(module/expanded-syntax binding/scope macro/definitions macro/interface
    module/protocol module/graph expansion/order))

(define (check-view session entity facet)
  (define store (session-store session))
  (define registry (session-registry session))
  (unless (ci:store-has? store entity facet)
    (error 'scheme-reader-macro-test "missing facet ~a for ~s"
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

(define (run-reader-macro src name)
  (define session (make-compile-session))
  (define store (session-store session))
  (register-scheme-reader-facets! session)
  (define sid (ci:path-source-id name))
  (define su (ci:make-source-unit sid 'scheme src name))
  (define-values (module-ids entry-id)
    (read-mixed-source! session su))
  (check-true (pair? module-ids))
  (check-true (ci:module-id? entry-id))
  (check-equal? (ci:module-id-path entry-id) 'm)
  ;; reader facets
  (check-true (ci:store-has? store sid 'source/unit))
  (check-view session sid 'source/unit)
  (define entry-header (ci:store-get store entry-id 'module/header))
  (check-true (cm:module-header? entry-header))
  (check-equal? (ci:module-id-lang (cm:module-header-module-id entry-header))
                'scheme)
  (define rt-mid
    (findf (lambda (mid) (equal? (ci:module-id-path mid) 'rt.demo))
           module-ids))
  (check-true (ci:module-id? rt-mid))
  (check-equal? (ci:module-id-lang rt-mid) 'rt)
  (for ([mid (in-list module-ids)])
    (for ([facet (in-list reader-facets)])
      (when (and (not (eq? facet 'source/unit))
                 (ci:store-has? store mid facet))
        (check-view session mid facet))))
  (define tree (ci:store-get store entry-id 'syntax/tree))
  (check-true (pair? (cs:syntax-tree-root-ids tree)))
  (for ([rid (in-list (cs:syntax-tree-root-ids tree))])
    (check-true (ci:srcloc? (cs:syntax-node-srcloc (cs:syntax-tree-ref tree rid)))))
  ;; macro facets
  (register-scheme-macro-facets! session)
  (define-values (expanded-mids expansion-order)
    (expand-scheme-program! session module-ids #:entry-module entry-id))
  (check-true (pair? expanded-mids))
  (check-true (pair? expansion-order))
  (check-true (and (member entry-id expanded-mids) #t))
  (for ([facet (in-list '(module/expanded-syntax binding/scope
                          macro/interface module/protocol module/graph))])
    (check-true (ci:store-has? store entry-id facet)
                (format "entry module missing ~a" facet))
    (check-view session entry-id facet))
  (check-true (ci:store-has? store entry-id 'macro/definitions))
  (define expanded (ci:store-get store entry-id 'module/expanded-syntax))
  (check-true (pair? (cm:expanded-module-form-ids expanded)))
  (define graph (ci:store-get store entry-id 'module/graph))
  (check-true (pair? (cm:module-graph-nodes graph)))
  (define seen-expansion-order?
    (for/or ([mid (in-list expanded-mids)])
      (ci:store-has? store mid 'expansion/order)))
  (define seen-defs?
    (for/or ([mid (in-list expanded-mids)])
      (pair? (ci:store-get store mid 'macro/definitions))))
  (check-true seen-expansion-order?)
  (check-true seen-defs?)
  (for ([mid (in-list expanded-mids)])
    (for ([facet (in-list macro-facets)])
      (when (ci:store-has? store mid facet)
        (check-view session mid facet))))
  session)

(define mixed-src
  #<<EOF
(module rt.demo rt
  (define (inc (b64 x)) b64 (return (+ x 1)))
  (provide inc))
(module m scheme
  (require rt.demo)
  (define (main) (inc 1))
  (provide main))
EOF
  )

(define mixed-session (run-reader-macro mixed-src "mixed.scm"))
(check-equal? (filter ci:diagnostic-error? (session-diagnostics mixed-session))
              '())

;; Shorthand module entry is normalized by the mixed reader.
(define short-session (make-compile-session))
(register-scheme-reader-facets! short-session)
(define short-su
  (ci:make-source-unit (ci:path-source-id "short.scm")
                       'scheme "scheme (define (main) 42)" "short.scm"))
(define-values (short-mids short-entry)
  (read-mixed-source! short-session short-su #:module-path 'app))
(check-true (ci:module-id? short-entry))
(check-equal? (ci:module-id-path short-entry) 'app)
(check-true (ci:store-has? (session-store short-session) short-entry 'module/header))

(printf "tests/scheme/scheme-reader-macro: ok\n")
