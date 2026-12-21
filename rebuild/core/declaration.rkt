#lang racket/base

;; Language-level declarations and symbol entities.

(provide (struct-out symbol-ref)
         (struct-out fun-decl)
         (struct-out formal-param)
         (struct-out global-decl)
         (struct-out type-decl)
         (struct-out symbol-declaration)
         make-symbol-ref make-fun-decl make-formal-param
         make-global-decl make-type-decl make-symbol-declaration
         symbol-declaration-payload-kind)

(require "info/api.rkt"
         "types.rkt")

(struct symbol-ref (symbol-id space srcloc origin) #:transparent)
(struct fun-decl
  (symbol-id label ret-type param-types srcloc origin) #:transparent)
(struct formal-param (index local-id type name srcloc) #:transparent)
(struct global-decl (symbol-id label type srcloc origin) #:transparent)
(struct type-decl (symbol-id type-id srcloc origin) #:transparent)
(struct symbol-declaration
  (id name kind srcloc origin payload) #:transparent)

(define (make-symbol-ref sid space loc origin)
  (symbol-ref sid space loc origin))
(define (make-fun-decl sid label ret param-types loc origin)
  (fun-decl sid label ret param-types loc origin))
(define (make-formal-param index lid type name loc)
  (formal-param index lid type name loc))
(define (make-global-decl sid label type loc origin)
  (global-decl sid label type loc origin))
(define (make-type-decl sid tid loc origin)
  (type-decl sid tid loc origin))
(define (make-symbol-declaration id name kind loc origin payload)
  (symbol-declaration id name kind loc origin payload))

(define (symbol-declaration-payload-kind d)
  (cond
    [(fun-decl? (symbol-declaration-payload d)) 'function]
    [(global-decl? (symbol-declaration-payload d)) 'global]
    [(type-decl? (symbol-declaration-payload d)) 'type]
    [else 'unknown]))
