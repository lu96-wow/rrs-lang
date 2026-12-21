#lang racket/base

;; Explicit macro-expansion context.

(provide (struct-out ectx)
         make-ectx
         current-expansion-context
         current-introduction-scopes
         current-local-stop-ids
         next-local-key
         map-syntax-scopes
         flip-syntax-scope
         add-syntax-scope
         make-form-syntax
         make-introduced-id
         make-introduced-form
         introduced-form
         empty-scope-form
         stx-track-origin
         stx-inherit-origin
         fresh-syntax-symbol)

(require "../common/api.rkt")

(struct ectx
  (world phase env context phase-env intro only-immediate? syntax-pvars)
  #:transparent)

(define (make-ectx world env
                   #:phase [phase phase-runtime]
                   #:context [context 'expression]
                   #:phase-env [phase-env #f]
                   #:intro [intro '()]
                   #:only-immediate? [only-immediate? #f]
                   #:syntax-pvars [syntax-pvars '()])
  (ectx world phase env context phase-env intro only-immediate?
        syntax-pvars))

(define current-expansion-context (make-parameter #f))
(define current-introduction-scopes (make-parameter '()))
(define current-local-stop-ids (make-parameter #f))

(define (next-local-key world)
  (make-key world 'local))

(define (map-syntax-scopes f s)
  (stx-map (lambda (x)
             (stx (stx-e x) (f (stx-scopes x))
                  (stx-srcloc x) (stx-props x)))
           s))

(define (flip-syntax-scope s sc)
  (map-syntax-scopes (lambda (ss) (scope-set-flip ss sc)) s))

(define (add-syntax-scope s sc)
  (map-syntax-scopes (lambda (ss) (scope-set-add ss sc)) s))

(define (make-introduced-id sym loc)
  (stx sym empty-scope-set loc (hash)))

(define (make-form-syntax head loc scopes elems [props (hash)])
  (define head-stx
    (if (stx? head) head (stx head scopes loc props)))
  (make-syntax-list (cons head-stx elems) scopes loc props))

(define (make-introduced-form head loc args)
  (make-form-syntax (make-introduced-id head loc) loc empty-scope-set args))

(define (introduced-form head args loc)
  (make-introduced-form head loc args))

(define (empty-scope-form head args loc)
  (make-form-syntax head loc empty-scope-set args))

(define (default-origin-id old)
  (cond
    [(identifier? old) old]
    [(and (stx? old) (pair? (stx-e old)) (identifier? (car (stx-e old))))
     (car (stx-e old))]
    [else #f]))

(define (merge-props-preserving new-props old-props)
  (for/fold ([out new-props]) ([(k v) (in-hash old-props)])
    (cond
      [(not (hash-has-key? out k)) (hash-set out k v)]
      [(equal? (hash-ref out k) v) out]
      [else (hash-set out k (cons (hash-ref out k) v))])))

;; Racket-style origin tracking: merge old properties into new without losing
;; new properties, and extend the origin chain with id.
(define (stx-track-origin new old [id (default-origin-id old)])
  (unless (stx? new) (raise-argument-error 'syntax-track-origin "stx?" new))
  (unless (stx? old) (raise-argument-error 'syntax-track-origin "stx?" old))
  (define old-props (stx-props old))
  (define old-origin (hash-ref old-props 'origin '()))
  (define old-props*
    (if id
        (hash-set old-props 'origin (cons id old-origin))
        old-props))
  (define merged (merge-props-preserving (stx-props new) old-props*))
  (stx (stx-e new) (stx-scopes new) (stx-srcloc new) merged))

;; Propagate an enclosing form's origin to children that do not have a more
;; specific origin of their own.
(define (stx-inherit-origin child parent)
  (define po (syntax-property parent 'origin))
  (if (and po (not (syntax-property child 'origin)))
      (syntax-property-set child 'origin po)
      child))

(define (fresh-syntax-symbol base)
  (define ctx (or (current-expansion-context)
                  (error 'fresh-syntax-symbol "no active expansion context")))
  (define sym
    (string->symbol
     (format "~a~a" base (alloc-symbol-id! (ectx-world ctx)))))
  (datum->syntax sym))
