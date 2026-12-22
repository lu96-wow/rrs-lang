#lang racket/base

;; Reader policy values.  The lexer/parser is shared; each language wraps it
;; with an explicit policy instead of duplicating the whole reader.

(provide reader-policy?
         reader-policy
         reader-policy-language
         reader-policy-allow-quote?
         reader-policy-integer-mode
         rt-policy
         scheme-policy)

(struct reader-policy (language allow-quote? integer-mode))

(define rt-policy
  (reader-policy 'rt #f 'exact-integer))

(define scheme-policy
  (reader-policy 'scheme #t 'exact-integer))
