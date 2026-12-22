#lang racket/base

;; Driver for the rebuilt rt vertical slice.
;;
;; source text/file
;;   -> frontend reader selector (normalizes module paths / injects defaults)
;;   -> compiler/macro expand-program (macro expansion, module graph, phase store)
;;   -> compiler/lang/{rt,scheme}/frontend (typed / resolved core AST)
;;   -> compiler/backend/rv64/{codegen,scheme-codegen} (flat RV64 image)

(provide compile-rt-source
         compile-rt-file
         compile-rt-forms
         compile-scheme-source
         compile-scheme-file
         compile-scheme-forms)

(require racket/list
         "common/api.rkt"
         "common/diagnostics.rkt"
         "frontend/reader.rkt"
         "macro/expand-program.rkt"
         "macro/model.rkt"
         "lang/rt/frontend.rkt"
         "lang/scheme/frontend.rkt"
         "backend/rv64/codegen.rkt"
         "backend/rv64/scheme-codegen.rkt")

(define (expand-and-compile forms entry-path)
  (with-diagnostic-boundary
   (lambda ()
     (define macro-program (expand-program forms))
     (define modules (macro-program-modules macro-program))
     (define-values (rt-program diags)
       (parse-rt-program/diags modules entry-path))
     (when (pair? diags) (raise-diagnostics! diags))
     (compile-rt-program rt-program))))

(define (compile-rt-forms forms [entry-path #f])
  (expand-and-compile forms entry-path))

(define (compile-rt-source source [name '<rt>] [entry-path #f])
  (define forms (read-program-string source name))
  (expand-and-compile forms entry-path))

(define (compile-rt-file path [entry-path #f])
  (define-values (forms entry) (read-program-file path))
  (expand-and-compile forms (or entry-path entry)))

;; ---------------------------------------------------------------------------
;; scheme minimal vertical slice

(define (expand-and-compile-scheme forms entry-path)
  (with-diagnostic-boundary
   (lambda ()
     (define macro-program (expand-program forms))
     (define modules (macro-program-modules macro-program))
     (define sc-program (parse-scheme-program modules entry-path))
     (compile-scheme-program sc-program))))

(define (compile-scheme-forms forms [entry-path #f])
  (expand-and-compile-scheme forms entry-path))

(define (compile-scheme-source source [name '<scheme>] [entry-path #f])
  (define forms (read-program-string source name))
  (expand-and-compile-scheme forms entry-path))

(define (compile-scheme-file path [entry-path #f])
  (define-values (forms entry) (read-program-file path))
  (expand-and-compile-scheme forms (or entry-path entry)))
