#lang racket/base

;; Expansion context.  This module is deliberately independent of the
;; expander so that phase code and macro transformers can use it without a
;; require cycle.

(provide (struct-out ectx)
         make-ectx
         current-expansion-context
         current-introduction-scopes
         next-local-key
         map-syntax-scopes
         flip-syntax-scope
         add-syntax-scope
         make-introduced-id
         make-introduced-form
         introduced-form
         empty-scope-form
         fresh-syntax-symbol
         make-form-syntax
         make-syntax-list)

(require "../common/api.rkt")

(struct ectx
  (world        ; explicit expander session state
   phase        ; named phase symbol
   env          ; initial-env hash
   context      ; 'expression | 'top | 'module
   phase-env   ; eval-frame | #f
   intro        ; (listof scope)
   only-immediate?)
  #:transparent)

(define (make-ectx world env
                   #:phase [phase phase-runtime]
                   #:context [context 'expression]
                   #:phase-env [phase-env #f]
                   #:intro [intro '()]
                   #:only-immediate? [only-immediate? #f])
  (ectx world phase env context phase-env intro only-immediate?))

(define current-expansion-context (make-parameter #f))
(define current-introduction-scopes (make-parameter '()))

(define (next-local-key world)
  (make-key world 'local))

(define (map-syntax-scopes f s)
  (stx-map (lambda (x) (stx (stx-e x) (f (stx-scopes x)) (stx-srcloc x) (stx-props x))) s))

(define (flip-syntax-scope s sc)
  (map-syntax-scopes (lambda (ss) (scope-set-flip ss sc)) s))

(define (add-syntax-scope s sc)
  (map-syntax-scopes (lambda (ss) (scope-set-add ss sc)) s))

(define (make-syntax-list elems loc scopes [props (hash)])
  (syntax-list-rebuild elems loc scopes props))

(define (make-form-syntax head loc scopes args [props (hash)])
  (define hid
    (if (stx? head)
        head
        (stx head scopes loc props)))
  (make-syntax-list (cons hid args) loc scopes props))

(define (make-introduced-id sym loc)
  (stx sym empty-scope-set loc (hash)))

(define (make-introduced-form head loc args)
  (make-form-syntax (make-introduced-id head loc) loc empty-scope-set args))

;; Common internal form: introduced head, already-ordered arguments, location.
(define (introduced-form head args loc)
  (make-introduced-form head loc args))

;; Form whose head may already be a syntax object and whose nodes carry no
;; additional scopes.
(define (empty-scope-form head args loc)
  (make-form-syntax head loc empty-scope-set args))

;; Deterministic fresh symbol for macro-generated temporaries.  The suffix
;; counter belongs to the active expansion session's scope-world.
(define (fresh-syntax-symbol base)
  (define ctx (or (current-expansion-context)
                  (error 'fresh-syntax-symbol "no active expansion context")))
  (define sym
    (string->symbol
     (format "~a~a" base (alloc-symbol-id! (ectx-world ctx)))))
  (datum->syntax #f sym))
