#lang racket/base

;; Layer 2 rt frontend tests: base pipeline, struct, asm, cond, multi-module,
;; negative diagnostics, and deterministic printing of every rt facet.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/string
         (prefix-in ci: "../../core/info/api.rkt")
         (prefix-in cm: "../../core/module.rkt")
         (prefix-in cir: "../../core/ir.rkt")
         "../../driver/session.rkt"
         "../../frontend/reader/rt.rkt"
         "../../frontend/macro/shared.rkt"
         "../../rt/frontend/program-layer.rkt")

(define rt-facets
  '(module/declarations symbol/declaration type/definition struct/layout
    module/exports module/imports module/entry binding/language
    function/raw-ast global/raw-init function/typed-ast
    function/optimized-ast function/constness
    function/storage function/address-taken
    function/core global/core module/core program/core-index))

(define (analyze-rt src [name 'rt-test.rt])
  (define session (make-compile-session))
  (define store (session-store session))
  (register-reader-facets! session)
  (register-macro-facets! session)
  (register-rt-facets! session)
  (define su (ci:make-source-unit (ci:path-source-id name) 'rt src name))
  (define-values (mids entry) (read-rt-source! session su))
  (define-values (emids _order)
    (expand-rt-program! session mids #:entry-module entry))
  (define pid
    (and (null? (session-diagnostics session))
         (analyze-rt-program! session emids entry #:image-init? #t)))
  (values session pid (session-diagnostics session)))

(define (check-rt-views session)
  (define store (session-store session))
  (define registry (session-registry session))
  (define seen 0)
  (define sorted-keys
    (sort (ci:store-all-keys store)
          string<?
          #:key (lambda (key)
                  (format "~s ~s"
                          (ci:info-key-facet key)
                          (ci:entity-id->datum (ci:info-key-entity key))))))
  (for ([k (in-list sorted-keys)])
    (define facet (ci:info-key-facet k))
    (when (member facet rt-facets)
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

(define (check-positive src name)
  (define-values (session pid diags) (analyze-rt src name))
  (check-equal? (map ci:diagnostic-message diags) '())
  (check-true (ci:program-id? pid) (format "~a" name))
  (check-true (ci:store-has? (session-store session) pid 'program/core-index))
  session)

;; ---------------------------------------------------------------------------
;; base pipeline

(define base-src
  #<<EOF
(module m rt
  (define (s64 g) 7)
  (define (add (s64 x) (s64 y)) s64
    (return (+ x y)))
  (define (main) s64
    (let (((s64 a) 1)
          ((s64 b) (+ a 2)))
      (set! g (add a b))
      (if (< a b) (return g) (return 0))))
  (provide g add main))
EOF
  )

(define base-session (check-positive base-src 'base.rt))
(define base-store (session-store base-session))
(define base-pid (findf (lambda (k)
                             (eq? (ci:info-key-facet k) 'program/core-index))
                           (ci:store-all-keys base-store)))
(define base-pci (ci:store-get base-store (ci:info-key-entity base-pid)
                               'program/core-index))
(check-true (cm:program-core-index? base-pci))
(check-equal? (length (cm:program-core-index-module-ids base-pci)) 1)
(check-equal? (length (cm:program-core-index-function-ids base-pci)) 2)
(check-equal? (length (cm:program-core-index-global-ids base-pci)) 1)
(define entry-mid (car (cm:program-core-index-module-ids base-pci)))
((lambda ()
   (check-true (ci:store-has? base-store entry-mid 'module/declarations))
   (check-true (ci:store-has? base-store entry-mid 'module/exports))
   (check-true (ci:store-has? base-store entry-mid 'module/imports))
   (check-true (ci:store-has? base-store entry-mid 'module/entry))
   (check-true (ci:store-has? base-store entry-mid 'binding/language))
   (check-true (ci:store-has? base-store entry-mid 'module/core))
   (for ([fid (in-list (cm:program-core-index-function-ids base-pci))])
     (for ([facet '(function/raw-ast function/typed-ast function/optimized-ast
                    function/constness function/storage function/address-taken
                    function/core)])
       (check-true (ci:store-has? base-store fid facet)
                   (format "missing ~a" facet))))
   (for ([gid (in-list (cm:program-core-index-global-ids base-pci))])
     (check-true (ci:store-has? base-store gid 'global/raw-init))
     (check-true (ci:store-has? base-store gid 'global/core)))))
(check-rt-views base-session)

;; ---------------------------------------------------------------------------
;; struct

(check-positive
 #<<EOF
(module m rt
  (struct Point ((x s64) (y s64)))
  (define (setp (Point p)) void
    (set! (field-ref p x) 1)
    (set! (field-ref p y) 2)
    (return))
  (provide setp))
EOF
 'struct.rt)

;; ---------------------------------------------------------------------------
;; inline asm

(check-positive
 #<<EOF
(module m rt
  (define (main) void
    (let (((s64 x) 0))
      (asm (bind ((out x t)))
           (effects)
           (li t 65))
      (return)))
  (provide main))
EOF
 'asm.rt)

;; ---------------------------------------------------------------------------
;; cond prelude macro

(check-positive
 #<<EOF
(module m rt
  (define (main) s64
    (let (((bool b) #t))
      (return (cond [b 1] [else 2]))))
  (provide main))
EOF
 'cond.rt)

;; ---------------------------------------------------------------------------
;; multi-module

(define multi-session
  (check-positive
   #<<EOF
(module app rt
  (require (only-in lib inc))
  (define (main) s64 (return (inc 1)))
  (provide main))
(module lib rt
  (define (inc (s64 x)) s64 (return (+ x 1)))
  (provide inc))
EOF
   'multi.rt))
(define multi-store (session-store multi-session))
(define multi-pid
  (for/first ([k (in-list (ci:store-all-keys multi-store))]
              #:when (eq? (ci:info-key-facet k) 'program/core-index))
    (ci:info-key-entity k)))
(define multi-pci (ci:store-get multi-store multi-pid 'program/core-index))
(check-equal? (length (cm:program-core-index-module-ids multi-pci)) 2)
(check-equal? (length (cm:program-core-index-function-ids multi-pci)) 3)
(check-true (andmap (lambda (mid) (ci:store-has? multi-store mid 'module/core))
                    (cm:program-core-index-module-ids multi-pci)))
(check-rt-views multi-session)

;; ---------------------------------------------------------------------------
;; negative diagnostic

(define-values (bad-session bad-pid bad-diags)
  (analyze-rt
   "(module m rt (define (main) s64 (return missing)) (provide main))"
   'bad.rt))
(check-false bad-pid)
(check-true (pair? bad-diags))
(check-true (ormap ci:diagnostic-error? bad-diags))
(check-true
 (ormap (lambda (d)
          (regexp-match? #rx"unbound variable: missing"
                         (ci:diagnostic-message d)))
        bad-diags))

(printf "tests/rt/frontend-pipeline: ok\n")
