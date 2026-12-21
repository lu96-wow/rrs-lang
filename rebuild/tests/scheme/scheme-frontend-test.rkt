#lang racket/base

;; Layer S2 scheme frontend tests: simple, struct, closure, multi-module,
;; negative diagnostics, and deterministic views for all S2 facets.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/string
         (prefix-in ci: "../../core/info/api.rkt")
         (prefix-in cm: "../../core/module.rkt")
         (prefix-in cir: "../../core/ir.rkt")
         "../../driver/session.rkt"
         "../../scheme/reader.rkt"
         "../../scheme/frontend/macro-layer.rkt"
         (prefix-in sf: "../../scheme/frontend/api.rkt"))

(define s2-facets
  '(module/declarations symbol/declaration type/definition scheme/record-layout
    module/exports module/imports scheme/imports module/entry binding/language
    scheme/raw-ast scheme/raw-init scheme/closures scheme/closure scheme/meta
    function/core global/core module/core program/core-index scheme/program))

(define (analyze-scheme src [name 'frontend-test.scm]
                        #:rt-providers [rt-providers (hash)])
  (define session (make-compile-session))
  (register-scheme-reader-facets! session)
  (register-scheme-macro-facets! session)
  (sf:register-scheme-facets! session)
  (define sid (ci:path-source-id name))
  (define su (ci:make-source-unit sid 'scheme src name))
  (define-values (mids entry) (read-mixed-source! session su))
  (define-values (emids _order)
    (if (or (null? mids) (pair? (session-diagnostics session)))
        (values '() '())
        (expand-scheme-program! session mids #:entry-module entry)))
  (define pid
    (and (not (or (null? emids) (pair? (session-diagnostics session))))
         (sf:analyze-scheme-program! session emids entry
                                     #:rt-providers rt-providers)))
  (values session pid (session-diagnostics session)))

(define (check-views session)
  (define store (session-store session))
  (define registry (session-registry session))
  (define keys
    (sort (ci:store-all-keys store)
          string<?
          #:key (lambda (k)
                  (format "~s ~s"
                          (ci:info-key-facet k)
                          (ci:entity-id->datum (ci:info-key-entity k))))))
  (define seen 0)
  (for ([k (in-list keys)])
    (define facet (ci:info-key-facet k))
    (when (member facet s2-facets)
      (set! seen (add1 seen))
      (define e (ci:info-key-entity k))
      (define sexp1 (ci:render-view-datum store e facet 'sexp #:registry registry))
      (define sexp2 (ci:render-view-datum store e facet 'sexp #:registry registry))
      (define sum1 (ci:render-view-datum store e facet 'summary #:registry registry))
      (define sum2 (ci:render-view-datum store e facet 'summary #:registry registry))
      (check-equal? sexp1 sexp2)
      (check-equal? sum1 sum2)
      (check-equal? (car sexp1) 'view)
      (check-equal? (list-ref sexp1 1) 'sexp)
      (check-equal? (list-ref sum1 1) 'summary)))
  (check-true (> seen 0)))

;; ---------------------------------------------------------------------------
;; simple program

(define-values (simple-session simple-pid simple-diags)
  (analyze-scheme "(module m scheme (define (main) 42) (provide main))"
                  "simple.scm"))
(check-equal? (filter ci:diagnostic-error? simple-diags) '())
(check-true (ci:program-id? simple-pid))
(define simple-store (session-store simple-session))
(check-true (ci:store-has? simple-store simple-pid 'program/core-index))
(check-true (ci:store-has? simple-store simple-pid 'scheme/program))
(define simple-pci (ci:store-get simple-store simple-pid 'program/core-index))
(check-true (cm:program-core-index? simple-pci))
(check-true (pair? (cm:program-core-index-module-ids simple-pci)))
(check-true (pair? (cm:program-core-index-function-ids simple-pci)))
(define simple-info (sf:scheme-program-info-for simple-store simple-pid))
(check-true (sf:scheme-program-info? simple-info))
(check-true (ci:label? (sf:scheme-program-info-start-label simple-info)))
(check-equal? (ci:label->chain (sf:scheme-program-info-entry-label simple-info))
              '(m main))
(check-views simple-session)

;; ---------------------------------------------------------------------------
;; struct, closure, multi-module program

(define multi-src
  #<<EOF
(module lib scheme
  (define-struct point (x y))
  (define answer 40)
  (define (make-adder n) (lambda (x) (+ x n)))
  (define (make-point x y) (point x y))
  (define (add-point p) (+ (point-x p) (point-y p)))
  (provide make-adder make-point add-point answer))
(module m scheme
  (require lib)
  (define (main) (+ ((make-adder answer) 1) (add-point (make-point 0 1))))
  (provide main))
EOF
  )

(define-values (multi-session multi-pid multi-diags)
  (analyze-scheme multi-src "multi.scm"))
(check-equal? (filter ci:diagnostic-error? multi-diags) '())
(check-true (ci:program-id? multi-pid))
(define multi-store (session-store multi-session))
(define multi-pci (ci:store-get multi-store multi-pid 'program/core-index))
(check-equal? (length (cm:program-core-index-module-ids multi-pci)) 2)
(check-true (>= (length (cm:program-core-index-function-ids multi-pci)) 4))
(check-true (pair? (ci:store-list multi-store 'scheme/record-layout)))
(check-true (pair? (ci:store-list multi-store 'scheme/closures)))
(check-true (pair? (ci:store-list multi-store 'scheme/raw-ast)))
(check-true (pair? (ci:store-list multi-store 'scheme/meta)))
(check-true (pair? (ci:store-list multi-store 'module/exports)))
(check-true (pair? (ci:store-list multi-store 'module/imports)))
(check-views multi-session)

;; ---------------------------------------------------------------------------
;; negative diagnostics

(define-values (bad-session bad-pid bad-diags)
  (analyze-scheme "(module m scheme (define (main) missing) (provide main))"
                  "bad.scm"))
(check-false bad-pid)
(check-true (pair? bad-diags))
(check-true (ormap ci:diagnostic-error? bad-diags))
(check-true
 (ormap (lambda (d)
          (string-contains? (ci:diagnostic-message d) "unbound variable: missing"))
        bad-diags))

(define-values (arity-session arity-pid arity-diags)
  (analyze-scheme "(module m scheme (define (main x) x) (provide main))"
                  "arity.scm"))
(check-false arity-pid)
(check-true (ormap (lambda (d)
                     (string-contains? (ci:diagnostic-message d)
                                       "entry function must take no parameters"))
                   arity-diags))

(printf "tests/scheme/scheme-frontend: ok\n")
