#lang racket/base

;; Syntax-phase lexical environment.  Values live in boxes so that `set!` and
;; closures share a location.

(provide (struct-out eval-frame)
         make-eval-frame
         make-phase-frame
         eval-frame-define!
         eval-frame-define-box!
         eval-frame-lookup
         eval-frame-lookup-box)

(require "../common/api.rkt")

(struct eval-frame (parent table) #:transparent)

(define (make-eval-frame [parent #f])
  (eval-frame parent (make-hash)))

(define (make-phase-frame)
  (define f (make-eval-frame #f))
  (eval-frame-define! f '#%syntax-case-bindings '())
  f)

(define (eval-frame-define! f key value)
  (hash-set! (eval-frame-table f) key (box value)))

;; Share an existing location, used when a phase value is imported from
;; another module.
(define (eval-frame-define-box! f key box)
  (hash-set! (eval-frame-table f) key box))

(define (eval-frame-lookup-box f key)
  (cond
    [(hash-ref (eval-frame-table f) key #f)]
    [(eval-frame-parent f) (eval-frame-lookup-box (eval-frame-parent f) key)]
    [else #f]))

(define (eval-frame-lookup f key)
  (define b (eval-frame-lookup-box f key))
  (and b (unbox b)))
