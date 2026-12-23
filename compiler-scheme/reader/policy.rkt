#lang racket/base

;; Scheme / scheme-runtime reader policies built from the shared policy struct
;; in the rt compiler project.

(provide scheme-policy
         scheme-runtime-policy)

(require (only-in "../../compiler/reader/policy.rkt" reader-policy))

(define scheme-policy
  (reader-policy 'scheme #t 'exact-integer))

(define scheme-runtime-policy
  (reader-policy 'scheme-runtime #f 'exact-integer))
