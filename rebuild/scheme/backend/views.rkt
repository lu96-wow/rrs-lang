#lang racket/base

;; Deterministic sexp/summary views for Layer S4 scheme backend facets.
;;
;; The scheme backend stores the same language-neutral core/frame/asm/data
;; records as the rt backend under the shared backend facet names, so it
;; reuses the generic backend projections.  Scheme-specific state metadata
;; facets (scheme/live-map, scheme/code-desc, scheme/case-desc,
;; scheme/global-roots) are projected by the S3 state views.

(provide register-scheme-backend-views!)

(require "../../backend/views.rkt"
         "../state/views.rkt")

(define (register-scheme-backend-views! session)
  (register-backend-views! session)
  (register-scheme-state-views! session)
  (void))
