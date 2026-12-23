#lang racket/base

;; Syntax objects as structs with an explicit printable view.
;;
;; `e` holds the payload: an atom, a vector of syntax objects, or a pair chain
;; whose cdr is the next syntax object (ending in a syntax-nil object).  Scopes
;; are a `scope-set`, `loc` is `#f` or `srcloc`, and properties are an immutable
;; hash.  Only boundary/dump code calls `printable->datum`/`stx->datum`.

(provide
 srcloc? srcloc srcloc-source srcloc-start srcloc-end
 origin? origin origin-phase origin-tag origin-loc
 location? location-srcloc
 stx? stx stx-e stx-scopes stx-srcloc stx-props
 identifier?
 syntax-nil? syntax-end? syntax-pair? syntax-null?
 syntax-list? syntax-car syntax-cdr
 make-syntax-nil syntax-list-rebuild make-syntax-list
 stx->datum stx->list syntax-list-elements
 syntax-property syntax-property-set
 stx-map syntax-head-symbol
 datum->syntax datum->syntax/context)

(require racket/list
         "printable.rkt"
         "scope-set.rkt")

;; ---------------------------------------------------------------------------
;; source locations

(struct srcloc (source start end)
  #:transparent
  #:property prop:printable
  (lambda (self)
    (list 'srcloc
          (srcloc-source self)
          (srcloc-start self)
          (srcloc-end self))))

;; A synthetic code/metadata origin: identifies the compiler phase/tag that
;; generated code and the source location it inherited (if any).
(struct origin (phase tag loc)
  #:transparent
  #:property prop:printable
  (lambda (self)
    (list 'origin
          (origin-phase self)
          (origin-tag self)
          (let ([l (origin-loc self)])
            (and l (list 'srcloc
                         (srcloc-source l)
                         (srcloc-start l)
                         (srcloc-end l)))))))

(define (location? x) (or (srcloc? x) (origin? x)))
(define (location-srcloc x)
  (cond
    [(srcloc? x) x]
    [(origin? x) (origin-loc x)]
    [else #f]))

;; ---------------------------------------------------------------------------
;; syntax objects

(struct syntax (e scopes loc props)
  #:property prop:printable
  (lambda (self)
    (list 'stx
          (syntax-payload-view self)
          (syntax-scopes self)
          (syntax-loc self)
          (syntax-props self))))

;; Public constructor with defaults.
(define (stx e [scopes empty-scope-set] [loc #f] [props (hash)])
  (unless (scope-set? scopes)
    (raise-argument-error 'stx "scope-set?" scopes))
  (unless (or (not loc) (srcloc? loc))
    (raise-argument-error 'stx "(or/c #f srcloc?)" loc))
  (unless (hash? props)
    (raise-argument-error 'stx "hash?" props))
  (syntax e scopes loc props))

(define (stx? x) (syntax? x))
(define (stx-e x) (syntax-e x))
(define (stx-scopes x) (syntax-scopes x))
(define (stx-srcloc x) (syntax-loc x))
(define (stx-props x) (syntax-props x))

(define (identifier? x)
  (and (stx? x) (symbol? (stx-e x))))

;; ---------------------------------------------------------------------------
;; datum-syntax list spine

(define (syntax-nil? x)
  (and (stx? x) (null? (stx-e x))))

(define (syntax-end? x) (syntax-nil? x))
(define (syntax-null? x) (syntax-nil? x))

(define (syntax-pair? x)
  (and (stx? x) (pair? (stx-e x))))

(define (make-syntax-nil scopes loc [props (hash)])
  (stx '() scopes loc props))

(define (make-syntax-list elems scopes loc [props (hash)])
  (for/fold ([out (make-syntax-nil scopes loc props)])
            ([x (in-list (reverse elems))])
    (stx (cons x out) scopes loc props)))

(define (syntax-list-rebuild elems loc scopes [props (hash)])
  (make-syntax-list elems scopes loc props))

(define (syntax-car x)
  (unless (syntax-pair? x)
    (raise-argument-error 'syntax-car "(and/c stx? syntax-pair?)" x))
  (car (stx-e x)))

(define (syntax-cdr x)
  (unless (syntax-pair? x)
    (raise-argument-error 'syntax-cdr "(and/c stx? syntax-pair?)" x))
  (cdr (stx-e x)))

(define (syntax-list? x)
  (cond
    [(syntax-end? x) #t]
    [(syntax-pair? x) (syntax-list? (syntax-cdr x))]
    [else #f]))

(define (stx->list x)
  (and (stx? x)
       (let loop ([s x] [acc '()])
         (cond
           [(syntax-end? s) (reverse acc)]
           [(syntax-pair? s)
            (loop (syntax-cdr s) (cons (syntax-car s) acc))]
           [else #f]))))

(define syntax-list-elements stx->list)

(define (syntax-head-symbol x)
  (define elems (stx->list x))
  (and elems
       (pair? elems)
       (identifier? (car elems))
       (stx-e (car elems))))

;; ---------------------------------------------------------------------------
;; datum conversion

(define (stx->datum x)
  (cond
    [(stx? x)
     (define e (stx-e x))
     (cond
       [(null? e) '()]
       [(pair? e)
        (cons (stx->datum (car e))
              (stx->datum (cdr e)))]
       [(vector? e)
        (for/vector ([v (in-vector e)]) (stx->datum v))]
       [else e])]
    [(pair? x)
     (cons (stx->datum (car x)) (stx->datum (cdr x)))]
    [(vector? x)
     (for/vector ([v (in-vector x)]) (stx->datum v))]
    [else x]))

;; ---------------------------------------------------------------------------
;; properties

(define (syntax-property x key [default #f])
  (unless (stx? x) (raise-argument-error 'syntax-property "stx?" x))
  (hash-ref (stx-props x) key default))

(define (syntax-property-set x key value)
  (unless (stx? x) (raise-argument-error 'syntax-property-set "stx?" x))
  (stx (stx-e x) (stx-scopes x) (stx-srcloc x)
       (hash-set (stx-props x) key value)))

;; ---------------------------------------------------------------------------
;; traversal and datum->syntax

(define (stx-map f x)
  (define (walk s)
    (unless (stx? s)
      (error 'stx-map "non-syntax node: ~s" s))
    (define e (stx-e s))
    (define e*
      (cond
        [(pair? e) (cons (walk (car e)) (walk (cdr e)))]
        [(vector? e) (for/vector ([y (in-vector e)]) (walk y))]
        [else e]))
    (f (stx e* (stx-scopes s) (stx-srcloc s) (stx-props s))))
  (walk x))

(define (datum->syntax/context ctx d)
  (define scopes (if (stx? ctx) (stx-scopes ctx) empty-scope-set))
  (define loc (and (stx? ctx) (stx-srcloc ctx)))
  (define props (if (stx? ctx) (stx-props ctx) (hash)))
  (let rebuild ([d d])
    (cond
      [(stx? d) d]
      [(pair? d)
       (stx (cons (rebuild (car d)) (rebuild (cdr d))) scopes loc props)]
      [(vector? d)
       (stx (for/vector ([x (in-vector d)]) (rebuild x)) scopes loc props)]
      [(null? d) (make-syntax-nil scopes loc props)]
      [else (stx d scopes loc props)])))

(define (datum->syntax d)
  (datum->syntax/context #f d))

;; Printable payload view: proper syntax lists become a list of child syntax
;; objects (which printable->datum renders recursively); improper lists keep
;; their dotted spine; atoms/vectors keep their payload.
(define (syntax-payload-view s)
  (define e (stx-e s))
  (cond
    [(null? e) '()]
    [(pair? e)
     (if (syntax-list? s)
         (stx->list s)
         (cons (syntax-car s) (syntax-cdr s)))]
    [(vector? e)
     (for/vector ([x (in-vector e)]) x)]
    [else e]))
