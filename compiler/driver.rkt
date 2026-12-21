#lang racket/base

;; Minimal driver for the first rt vertical slice.
;;
;;   source text/file
;;     -> independent rt reader (default rt syntax module injected)
;;     -> shared macro frontend (expand-program)
;;     -> rt frontend (parse-rt-program -> printable AST)
;;     -> RV64 backend (compile-rt-program -> flat image bytes)

(provide compile-rt-source
         compile-rt-file
         compile-rt-forms)

(require racket/list
         "common/api.rkt"
         "common/module-path.rkt"
         "common/error.rkt"
         "macro/api.rkt"
         "lang/rt/reader.rkt"
         "lang/rt/frontend.rkt"
         "backend/rv64/codegen.rkt")

(define (expand-and-compile forms entry-path)
  (with-diagnostic-boundary
   (lambda ()
     (define macro-program (expand-program forms))
     (define modules (map cadr (macro-program-modules macro-program)))
     (define rt-program (parse-rt-program modules entry-path))
     (compile-rt-program rt-program))))

(define (compile-rt-forms forms [entry-path #f])
  (expand-and-compile forms entry-path))

(define (compile-rt-source source [name '<rt>] [entry-path #f])
  (define forms (read-program-string source name))
  (expand-and-compile forms entry-path))

(define (compile-rt-file path [entry-path #f])
  (define-values (forms entry-module) (read-program-file path))
  (define ep (or entry-path (and entry-module (entry-module-path entry-module))))
  (expand-and-compile forms ep))
