#lang racket/base

;; Layer S1 scheme reader facet schemas and views.
;;
;; The scheme/mixed readers write the same core reader records as the rt
;; reader (source-unit, module-header, module-draft, protocol forms, source
;; deps and syntax-tree), so they use the existing deterministic frontend views.
;; Registration is idempotent: schemas and views are stored in hash tables.

(provide register-scheme-reader-schemas!
         register-scheme-reader-views!
         register-scheme-reader-facets!)

(require "../../core/info/api.rkt"
         "../../driver/session.rkt"
         "../../frontend/views.rkt")

(define (register-scheme-reader-schemas! session)
  (define store (session-store session))
  (for ([schema
         (list
          (make-facet-schema 'source/unit 'source 'one 'source-unit
                             #:producer 'frontend-reader
                             #:views '(sexp summary))
          (make-facet-schema 'module/header 'module 'one 'module-header
                             #:producer 'frontend-reader
                             #:views '(sexp summary))
          (make-facet-schema 'module/draft 'module 'one 'module-draft
                             #:producer 'frontend-reader
                             #:views '(sexp summary))
          (make-facet-schema 'module/protocol-forms 'module 'collection
                             'protocol-form-list
                             #:producer 'frontend-reader
                             #:views '(sexp summary))
          (make-facet-schema 'module/deps 'module 'one 'source-deps
                             #:producer 'frontend-reader
                             #:views '(sexp summary))
          (make-facet-schema 'syntax/tree 'module 'one 'syntax-tree
                             #:producer 'frontend-reader
                             #:views '(sexp summary)))])
    (register-schema! store schema))
  (void))

(define (register-scheme-reader-views! session)
  ;; Shared deterministic views for all reader facets.
  (register-reader-views! session)
  (void))

(define (register-scheme-reader-facets! session)
  (register-scheme-reader-schemas! session)
  (register-scheme-reader-views! session)
  (void))
