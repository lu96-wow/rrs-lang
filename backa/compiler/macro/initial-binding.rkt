#lang racket/base

;; Initial macro-language bindings as explicit data.
;;
;; This is macro-frontend infrastructure, not a language value/type binding.
;; `origin` is core-form | primitive | prelude; `payload` is the core-form tag
;; when origin = core-form.

(provide (struct-out initial-binding)
         empty-initial-env
         initial-env-add
         initial-env-ref)

(struct initial-binding (origin payload) #:transparent)

;; immutable hash[(list phase space name) -> initial-binding]
(define empty-initial-env (hash))

(define (initial-env-add env phase space name origin [payload #f])
  (hash-set env (list phase space name) (initial-binding origin payload)))

(define (initial-env-ref env phase space name)
  (hash-ref env (list phase space name) #f))
