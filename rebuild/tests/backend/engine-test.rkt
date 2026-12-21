#lang racket/base

;; Layer 3 backend engine tests on compiled program facets and views.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         (prefix-in ci: "../../core/info/api.rkt")
         (prefix-in ca: "../../core/artifact.rkt")
         (prefix-in cm: "../../core/module.rkt")
         (prefix-in cir: "../../core/ir.rkt")
         "../../driver/session.rkt"
         "../../frontend/reader/rt.rkt"
         "../../frontend/macro/shared.rkt"
         "../../rt/frontend/program-layer.rkt"
         "../../backend/engine.rkt")

(define backend-facets
  '(function/final function/frame module/asm module/data module/metadata
    program/final-index program/asm program/data program/metadata))

(define src
  #<<EOF
(module m rt
  (struct Point ((x s64) (y s64)))
  (define (s64 g) (+ 1 2))
  (define (add (s64 a) (s64 b)) s64 (return (+ a b)))
  (define (main) s64 (return (add g 3)))
  (provide g add main))
EOF
  )

(define session (make-compile-session))
(define store (session-store session))
(define registry (session-registry session))
(register-reader-facets! session)
(register-macro-facets! session)
(register-rt-facets! session)
(register-backend-facets! session)
(define su (ci:make-source-unit (ci:path-source-id "backend-test.rt")
                                'rt src "backend-test.rt"))
(define-values (mids entry) (read-rt-source! session su))
(define-values (emids _order) (expand-rt-program! session mids #:entry-module entry))
(define pid (analyze-rt-program! session emids entry #:image-init? #t))
(check-true (ci:program-id? pid))
(check-equal? (map ci:diagnostic-message (session-diagnostics session)) '())
(run-backend-for-program! session pid)
(check-equal? (map ci:diagnostic-message (session-diagnostics session)) '())

(define pci (ci:store-get store pid 'program/core-index))
(define module-ids (cm:program-core-index-module-ids pci))
(define function-ids (cm:program-core-index-function-ids pci))
(check-true (pair? module-ids))
(check-true (pair? function-ids))

;; per-function final/frame
(for ([fid (in-list function-ids)])
  (define final (ci:store-get store fid 'function/final))
  (define frame (ci:store-get store fid 'function/frame))
  (check-true (cir:core-function? final))
  (check-true (ca:frame-layout? frame))
  (check-true (> (ca:frame-layout-size frame) 0))
  (check-true (pair? (cir:core-function-blocks final))))

;; per-module outputs
(for ([mid (in-list module-ids)])
  (define m-asm (ci:store-get store mid 'module/asm))
  (define m-data (ci:store-get store mid 'module/data))
  (define m-meta (ci:store-get store mid 'module/metadata))
  (check-true (ca:asm-program? m-asm))
  (check-true (pair? (ca:asm-program-items m-asm)))
  (check-true (list? m-data))
  (check-true (list? m-meta))
  (check-true (> (length (ca:asm-program-items m-asm)) 0))
  (check-true (or (pair? m-data) (pair? m-meta))))

;; program-level outputs
(define final-index (ci:store-get store pid 'program/final-index))
(define p-asm (ci:store-get store pid 'program/asm))
(define p-data (ci:store-get store pid 'program/data))
(define p-meta (ci:store-get store pid 'program/metadata))
(check-equal? final-index function-ids)
(check-true (ca:asm-program? p-asm))
(check-true (pair? (ca:asm-program-items p-asm)))
(check-true (pair? p-data))
(check-true (pair? p-meta))
(define asm-items (ca:asm-program-items p-asm))
(check-true (ormap ca:asm-label-item? asm-items))
(check-true (ormap ca:asm-insn-item? asm-items))

;; deterministic sexp/summary views for every backend facet
(define seen 0)
(for ([k (in-list (sort (ci:store-all-keys store)
                        string<?
                        #:key (lambda (key)
                                (format "~s ~s"
                                        (ci:info-key-facet key)
                                        (ci:entity-id->datum
                                         (ci:info-key-entity key))))))])
  (define facet (ci:info-key-facet k))
  (when (member facet backend-facets)
    (set! seen (add1 seen))
    (define e (ci:info-key-entity k))
    (define sexp1 (ci:render-view-datum store e facet 'sexp #:registry registry))
    (define sexp2 (ci:render-view-datum store e facet 'sexp #:registry registry))
    (define sum1 (ci:render-view-datum store e facet 'summary #:registry registry))
    (define sum2 (ci:render-view-datum store e facet 'summary #:registry registry))
    (check-equal? sexp1 sexp2)
    (check-equal? sum1 sum2)
    (check-equal? (car sexp1) 'view)
    (check-equal? (list-ref sexp1 1) 'sexp)))
(check-true (> seen 0))

(printf "tests/backend/engine: ok\n")
