#lang racket/base

;; Scheme language/compiler public facade.

(provide (all-from-out "boundary/manifest.rkt"
                       "boundary/helpers.rkt"
                       "reader.rkt"
                       "datum.rkt"
                       "names.rkt"
                       "objects.rkt"
                       "errors.rkt"
                       "forms.rkt"
                       "imports.rkt"
                       "provides.rkt"
                       "declare.rkt"
                       "parse.rkt"
                       "closure.rkt"
                       "lower.rkt"
                       "frontend.rkt"
                       "program.rkt"
                       "driver.rkt"
                       "backend/profile.rkt")
         verify-core)

(require "boundary/manifest.rkt"
         "boundary/helpers.rkt"
         "reader.rkt"
         "datum.rkt"
         "names.rkt"
         "objects.rkt"
         "errors.rkt"
         "forms.rkt"
         "imports.rkt"
         "provides.rkt"
         "declare.rkt"
         "parse.rkt"
         "closure.rkt"
         "lower.rkt"
         "frontend.rkt"
         "program.rkt"
         "driver.rkt"
         "backend/profile.rkt"
         "../../rt/compiler/core/verify.rkt")

;; Scheme-profile convenience wrapper.
(define (verify-core core)
  (verify-core/profile scheme-profile core))
