#lang racket/base

;; Scheme frontend prepare slice test: reader + macro expansion -> declare ->
;; parse produces printable declarations and raw scheme AST.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../../rt/compiler/common/api.rkt"
         "../../../rt/compiler/macro/api.rkt"
         "../../compiler/reader.rkt"
         "../../compiler/frontend.rkt"
         "../../compiler/imports.rkt"
         "../../compiler/boundary/manifest.rkt"
         "../../compiler/datum.rkt"
         "../../../rt/compiler/core/link-contract.rkt")

(define (module-datum mp forms)
  (findf (lambda (f)
           (and (pair? (stx->datum f))
                (eq? (car (stx->datum f)) 'module)
                (equal? (cadr (stx->datum f)) mp)))
         forms))

(define (prepare src [mp 'm])
  (define world (make-scope-world))
  (define program
    (expand-program (read-program-string src mp #:module-path mp)
                   #:scope-world world))
  (prepare-scheme-module (program-module program mp)
                         #:scope-world world))

;; function + global declarations and raw AST
(define-values (decls raw diags)
  (prepare
   "(module m scheme
      (define (add x y) (+ x y))
      (define answer 42)
      (provide add answer))"))
(check-equal? diags '())
(check-true (scheme-declarations? decls))
(check-equal? (scheme-declarations-path decls) 'm)
(define funs (scheme-declarations-funs decls))
(define globals (scheme-declarations-globals decls))
(check-equal? (map scheme-fun-decl-name funs) '(add))
(check-equal? (map scheme-fun-decl-arity funs) '(2))
(check-equal? (map scheme-global-decl-name globals) '(answer))
(check-equal? (sort (map symbol->string
                         (map scheme-export-decl-name
                              (scheme-declarations-exports decls)))
                    string<?)
              '("add" "answer"))
(check-equal? (length (scheme-module-funs raw)) 1)
(check-true (s-prim? (scheme-fun-body (car (scheme-module-funs raw)))))

;; default surface syntax expands before declare/parse
(define-values (decls2 raw2 diags2)
  (prepare
   "(module m2 scheme
      (define (choose x)
        (if (zero? x) 'yes 'no))
      (provide choose))"
   'm2))
(check-equal? diags2 '())
(check-equal? (map scheme-fun-decl-name (scheme-declarations-funs decls2))
              '(choose))
(check-equal? (length (scheme-module-funs raw2)) 1)

;; shorthand module works too
(define-values (decls3 raw3 diags3)
  (prepare "scheme (define (main) 42) (provide main)" 'main))
(check-equal? diags3 '())
(check-equal? (map scheme-fun-decl-name (scheme-declarations-funs decls3))
              '(main))

;; L2 boundary manifest entries project into scheme require bindings and parse
;; calls as `s-boundary` nodes keyed by the manifest entry symbol.
(define bworld (make-scope-world))
(define bsrc
  "(module rt.demo scheme (define dummy 0))
   (module app scheme
     (require rt.demo)
     (define (main) (inc 41))
     (provide main))")
(define bprogram
  (expand-program
   (read-program-string bsrc 'app #:module-path 'app)
   #:scope-world bworld))
(define bmm (program-module bprogram 'app))
(define bmanifest
  (make-scheme-boundary-manifest
   (list (make-boundary-entry '(rt.demo inc) '(fixnum) 'fixnum #f '(leaf)))))
(define-values (bimports bidiags)
  (project-scheme-imports bmm (hash) #:rt-providers (hash 'rt.demo bmanifest)))
(check-equal? bidiags '())
(define-values (bdecls braw bpdiags)
  (prepare-scheme-module bmm #:imports bimports #:scope-world bworld))
(check-equal? bpdiags '())
(define bfun (car (scheme-module-funs braw)))
(check-true (s-boundary? (scheme-fun-body bfun)))
(check-equal? (s-boundary-entry (scheme-fun-body bfun)) '(rt.demo inc))
(check-equal? (length (s-boundary-args (scheme-fun-body bfun))) 1)

(printf "tests/frontend/prepare: ok\n")
