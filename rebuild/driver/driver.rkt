#lang racket/base

;; Top-level rt compile driver over the CompileStore/session pipeline.
;;
;;   source/file
;;     -> reader facets
;;     -> macro facets
;;     -> rt frontend facets (declare..lower, program/core-index)
;;     -> backend facets (final/frame/asm/data/metadata)
;;     -> rt world artifact / image plan / image
;;
;; `analyze-*` return (values session diagnostics) and never raise for user
;; diagnostics.  `compile-*` raise at the driver boundary when the session
;; contains error diagnostics.

(provide analyze-rt-source
         analyze-rt-file
         compile-rt-source
         compile-rt-file
         default-image-base)

(require racket/file
         racket/list
         racket/path
         (prefix-in ci: "../core/info/api.rkt")
         "../frontend/reader/rt.rkt"
         "../frontend/macro/shared.rkt"
         "../rt/frontend/program-layer.rkt"
         "../backend/engine.rkt"
         "../link/world-image.rkt"
         "session.rkt"
         (prefix-in oimage: "../compat/compiler/core/image.rkt"))

(define default-image-base oimage:default-image-base)

(define (source-id-for-name name)
  (cond
    [(ci:source-id? name) name]
    [(path? name) (ci:path-source-id (path->string name))]
    [(string? name) (ci:path-source-id name)]
    [(symbol? name) (ci:virtual-source-id (symbol->string name))]
    [else (ci:virtual-source-id (format "~a" name))]))

(define (register-all-facets! session)
  (register-reader-facets! session)
  (register-macro-facets! session)
  (register-rt-facets! session)
  (register-backend-facets! session)
  (register-world-image-facets! session)
  (void))

(define (session-has-errors? session)
  (for/or ([d (in-list (session-diagnostics session))])
    (ci:diagnostic-error? d)))

(define (finish-pipeline! session module-ids entry-id base image-init?)
  (define-values (expanded-mids _order)
    (if (session-has-errors? session)
        (values '() '())
        (expand-rt-program! session module-ids #:entry-module entry-id)))
  (define program-id
    (if (session-has-errors? session)
        #f
        (analyze-rt-program! session expanded-mids entry-id
                             #:image-init? image-init?)))
  (when (and program-id (not (session-has-errors? session)))
    (run-backend-for-program! session program-id))
  (when (and program-id (not (session-has-errors? session)))
    (build-rt-world-image! session program-id
                           #:base base
                           #:image-init? image-init?))
  (values session (session-diagnostics session)))

(define (analyze-rt-source source [name '<source>]
                           #:module-path [module-path #f]
                           #:base [base default-image-base]
                           #:image-init? [image-init? #t])
  (define session (make-compile-session))
  (register-all-facets! session)
  (define sid (source-id-for-name name))
  (define su (ci:make-source-unit sid 'rt source
                                  (ci:source-id->display sid)))
  (define-values (module-ids entry-id)
    (read-rt-source! session su #:module-path module-path))
  (finish-pipeline! session module-ids entry-id base image-init?))

(define (analyze-rt-file path
                         #:module-path [module-path #f]
                         #:base [base default-image-base]
                         #:image-init? [image-init? #t])
  (define session (make-compile-session))
  (register-all-facets! session)
  (define-values (module-ids entry-id)
    (if module-path
        ;; Explicit module-path requests source-based reading of the file text.
        (let* ([abs (simplify-path
                     (path->complete-path
                      (if (path? path) path (string->path path)))
                     #f)]
               [text (if (file-exists? abs) (file->string abs) "")])
          (read-rt-source!
           session
           (ci:make-source-unit (ci:path-source-id (path->string abs))
                                'rt text (path->string abs))
           #:module-path module-path))
        (read-rt-file! session path)))
  (finish-pipeline! session module-ids entry-id base image-init?))

(define (raise-if-errors! session diags)
  (define errors
    (filter ci:diagnostic-error? diags))
  (when (pair? errors)
    (error 'compile-rt "~a" (ci:diagnostics->text errors #f))))

(define (compile-rt-source source [name '<source>]
                           #:module-path [module-path #f]
                           #:base [base default-image-base]
                           #:image-init? [image-init? #t])
  (define-values (session diags)
    (analyze-rt-source source name
                       #:module-path module-path
                       #:base base
                       #:image-init? image-init?))
  (raise-if-errors! session diags)
  session)

(define (compile-rt-file path
                         #:module-path [module-path #f]
                         #:base [base default-image-base]
                         #:image-init? [image-init? #t])
  (define-values (session diags)
    (analyze-rt-file path
                     #:module-path module-path
                     #:base base
                     #:image-init? image-init?))
  (raise-if-errors! session diags)
  session)
