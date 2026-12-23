#lang racket/base

;; Scheme compiler driver.  The scheme project depends only one-way on the rt
;; compiler project: common diagnostics, macro expansion, and language-neutral
;; RV64 infrastructure are borrowed from ../compiler.
;;
;; source/file
;;   -> scheme frontend reader (scheme / scheme-runtime modules)
;;   -> macro expand-program (scheme user modules only)
;;   -> scheme frontend (binding-resolved Core AST)
;;   -> scheme Core IR -> scheme LIR + builtin scheme-runtime
;;   -> optimize -> liveness -> regalloc -> assign -> emit -> flat image.

(provide compile-scheme-source
         compile-scheme-forms
         compile-scheme-file)

(require racket/list
         "../compiler/common/api.rkt"
         "../compiler/common/diagnostics.rkt"
         "frontend/reader.rkt"
         "../compiler/reader/module.rkt"
         "../compiler/macro/expand-program.rkt"
         "../compiler/macro/model.rkt"
         "lang/scheme/frontend.rkt"
         "lang/scheme-runtime/frontend.rkt"
         "backend/scheme/compile.rkt")

;; ---------------------------------------------------------------------------
;; scheme pipeline (sc-program -> scheme Core IR -> RV64 image)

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
