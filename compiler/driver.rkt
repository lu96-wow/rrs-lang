#lang racket/base

;; Driver for the rebuilt rt vertical slice.
;;
;; source text/file
;;   -> frontend reader selector (normalizes module paths / injects defaults)
;;   -> compiler/macro expand-program (macro expansion, module graph, phase store)
;;   -> compiler/lang/rt/frontend (typed AST)
;;   -> compiler/backend/rt/compile (LIR -> optimization -> liveness/RA -> emit)

(provide compile-rt-source
         compile-rt-source/interface
         compile-rt-file
         compile-rt-file/interface
         compile-rt-forms
         compile-rt-forms/interface
         compile-scheme-source
         compile-scheme-forms
         compile-scheme-file)

(require racket/list
         "common/api.rkt"
         "common/diagnostics.rkt"
         "frontend/reader.rkt"
         "reader/module.rkt"
         "macro/expand-program.rkt"
         "macro/model.rkt"
         "lang/rt/frontend.rkt"
         "lang/scheme/frontend.rkt"
         "lang/scheme-runtime/frontend.rkt"
         "backend/rt/compile.rkt"
         "backend/scheme/compile.rkt")

(define (expand-and-compile/interface forms entry-path)
  (with-diagnostic-boundary
   (lambda ()
     (define macro-program (expand-program forms))
     (define modules (macro-program-modules macro-program))
     (define-values (rt-program diags)
       (parse-rt-program/diags modules entry-path))
     (when (pair? diags) (raise-diagnostics! diags))
     (compile-rt-program/interface rt-program))))

(define (compile-rt-forms/interface forms [entry-path #f])
  (expand-and-compile/interface forms entry-path))

(define (compile-rt-forms forms [entry-path #f])
  (define-values (image _interface)
    (expand-and-compile/interface forms entry-path))
  image)

(define (compile-rt-source/interface source [name '<rt>] [entry-path #f])
  (define forms (read-program-string source name))
  (expand-and-compile/interface forms entry-path))

(define (compile-rt-source source [name '<rt>] [entry-path #f])
  (define-values (image _interface)
    (compile-rt-source/interface source name entry-path))
  image)

(define (compile-rt-file/interface path [entry-path #f])
  (define-values (forms entry) (read-program-file path))
  (expand-and-compile/interface forms (or entry-path entry)))

(define (compile-rt-file path [entry-path #f])
  (define-values (image _interface)
    (compile-rt-file/interface path entry-path))
  image)

;; ---------------------------------------------------------------------------
;; scheme driver (sc-program -> scheme Core IR -> RV64 image)

(define (scheme-runtime-module-form? f)
  (and (module-form? f)
       (eq? (module-form-language f) 'scheme-runtime)))

(define (expand-and-compile-scheme forms entry-path)
  (with-diagnostic-boundary
   (lambda ()
     (define-values (rt-forms scheme-forms)
       (partition scheme-runtime-module-form? forms))
     (define runtime-program
       (and (pair? rt-forms) (parse-scheme-runtime-program rt-forms)))
     (define macro-program (expand-program scheme-forms))
     (define modules (macro-program-modules macro-program))
     (define scheme-program (parse-scheme-program modules entry-path))
     (compile-scheme-program scheme-program runtime-program))))

(define (compile-scheme-forms forms [entry-path #f])
  (expand-and-compile-scheme forms entry-path))

(define (compile-scheme-source source [name '<scheme>] [entry-path #f])
  (define forms (read-program-string source name))
  (expand-and-compile-scheme forms entry-path))

(define (compile-scheme-file path [entry-path #f])
  (define-values (forms entry) (read-program-file path))
  (expand-and-compile-scheme forms (or entry-path entry)))
