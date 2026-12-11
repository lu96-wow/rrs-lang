#lang racket/base

;; Minimal lexical environment used by the phase-1 (macro) evaluator.
;; Values live in boxes so that phase-1 `set!` and closures share a location.

(provide
 (struct-out eval-frame)
 make-eval-frame
 make-phase1-frame
 eval-frame-define!
 eval-frame-lookup
 eval-frame-lookup-box)

(struct eval-frame (parent table) #:transparent)

(define (make-eval-frame [parent #f])
  (eval-frame parent (make-hash)))

;; Root frame for phase-1 evaluation.  `syntax-case` reads this well-known
;; variable for the current pattern bindings; an empty alist means "no pattern
;; variables in scope".
(define (make-phase1-frame)
  (define f (make-eval-frame #f))
  (eval-frame-define! f '#%syntax-case-bindings '())
  f)

(define (eval-frame-define! f key value)
  (hash-set! (eval-frame-table f) key (box value)))

(define (eval-frame-lookup f key)
  (define b (eval-frame-lookup-box f key))
  (and b (unbox b)))

(define (eval-frame-lookup-box f key)
  (cond
    [(hash-ref (eval-frame-table f) key #f)]
    [(eval-frame-parent f) (eval-frame-lookup-box (eval-frame-parent f) key)]
    [else #f]))
