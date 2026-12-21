#lang racket/base

;; Layer S1 scheme macro-frontend translator facade.
;;
;; Reuses the shared macro frontend expansion engine and its core facet
;; translation, but supplies the mixed reader loader so scheme dependencies and
;; mixed rt/scheme modules are loaded through the scheme/mixed reader path.

(provide register-scheme-macro-facets!
         expand-scheme-program!)

(require "../reader.rkt"
         (prefix-in shared: "../../frontend/macro/shared.rkt"))

(define (register-scheme-macro-facets! session)
  (register-scheme-reader-facets! session)
  (shared:register-macro-facets! session)
  (void))

(define (expand-scheme-program! session module-ids
                                #:entry-module [entry-id #f])
  (register-scheme-macro-facets! session)
  (shared:expand-program!
   session module-ids
   #:entry-module entry-id
   #:load-module (lambda (dep)
                   (read-legacy-mixed-module-file session dep))))
