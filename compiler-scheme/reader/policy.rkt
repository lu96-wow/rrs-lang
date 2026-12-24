#lang racket/base

;; Scheme reader policy built from the shared policy struct in the rt compiler
;; project.

(provide scheme-policy)

(require (only-in "../../compiler/reader/policy.rkt" reader-policy))

(define scheme-policy
  (reader-policy 'scheme #t 'exact-integer))
