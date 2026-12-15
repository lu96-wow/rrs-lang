#lang racket/base

;; Syntax objects, encoded as printable tagged lists.
;;
;;   (srcloc source start end)
;;   (stx e scopes srcloc props)
;;
;; `props` is a deterministic alist `((key . value) ...)`; hash inputs are
;; accepted by the constructor for compatibility.  `scopes` is a scope-set
;; (see scope.rkt).  Only the reader and `datum->syntax` manufacture srclocs.

(provide
 srcloc? srcloc srcloc-source srcloc-start srcloc-end
 stx? stx stx-e stx-scopes stx-srcloc stx-props
 identifier?
 syntax-nil?
 syntax-end?
 syntax-pair?
 syntax-null?
 syntax-list?
 syntax-car
 syntax-cdr
 make-syntax-nil
 syntax-list-rebuild
 stx->datum
 stx->list
 syntax-list-elements
 stx-property
 stx-property-set
 stx-track-origin
 stx-map
 syntax-head-symbol)

(require racket/list
         "sexp.rkt")

(define (srcloc? x) (tagged-list? x 'srcloc))
(define (srcloc source start end) (list 'srcloc source start end))
(define (srcloc-source l) (list-ref l 1))
(define (srcloc-start l) (list-ref l 2))
(define (srcloc-end l) (list-ref l 3))

(define (normalize-props p)
  (cond
    [(hash? p)
     (sort (for/list ([(k v) (in-hash p)]) (cons k v))
           (lambda (a b) (string<? (format "~s" (car a)) (format "~s" (car b)))))]
    [(list? p) p]
    [else '()]))

(define (stx? x) (tagged-list? x 'stx))
(define (stx e scopes srcloc props)
  (list 'stx e scopes srcloc (normalize-props props)))
(define (stx-e x) (list-ref x 1))
(define (stx-scopes x) (list-ref x 2))
(define (stx-srcloc x) (list-ref x 3))
(define (stx-props x) (list-ref x 4))

(define (identifier? x)
  ;; `nil` is the empty list, not an identifier, even though it is a symbol.
  (and (stx? x) (symbol? (stx-e x)) (not (eq? (stx-e x) 'nil))))

;; Return the leading identifier symbol of a proper syntax list, or #f.
(define (syntax-head-symbol x)
  (define elems (stx->list x))
  (and elems (identifier? (car elems)) (stx-e (car elems))))

;; The canonical empty list.
(define (syntax-nil? x)
  (and (stx? x) (eq? (stx-e x) 'nil)))

;; A list terminator: `nil` (new) or host `'()` (old producers).
(define (syntax-end? x)
  (and (stx? x)
       (let ([e (stx-e x)])
         (or (eq? e 'nil) (null? e)))))

(define (make-syntax-nil scopes loc [props '()])
  (stx 'nil scopes loc props))

(define (syntax-list-rebuild elems loc scopes [props (hash)])
  (for/fold ([out (make-syntax-nil scopes loc props)])
            ([x (in-list (reverse elems))])
    (stx (cons x out) scopes loc props)))

;; ---------------------------------------------------------------------------
;; datum-syntax list spine operations
;;
;; Our syntax objects are printable datum records, not opaque Racket syntax
;; structs.  These operations expose the pair/null spine directly so macro code
;; can walk a syntax list one cell at a time without going through host data.

(define (syntax-pair? x)
  (and (stx? x) (pair? (stx-e x))))

(define (syntax-null? x)
  (syntax-end? x))

(define (syntax-list? x)
  (cond
    [(syntax-end? x) #t]
    [(syntax-pair? x) (syntax-list? (syntax-cdr x))]
    [else #f]))

(define (syntax-car x)
  (unless (syntax-pair? x)
    (raise-argument-error 'syntax-car "(and/c syntax? syntax-pair?)" x))
  (car (stx-e x)))

(define (syntax-cdr x)
  (unless (syntax-pair? x)
    (raise-argument-error 'syntax-cdr "(and/c syntax? syntax-pair?)" x))
  (cdr (stx-e x)))

;; ---------------------------------------------------------------------------
;; conversion

(define (stx->datum x)
  (define (nil-terminated? s)
    (cond
      [(syntax-end? s) #t]
      [(and (stx? s) (pair? (stx-e s))) (nil-terminated? (cdr (stx-e s)))]
      [else #f]))
  (cond
    [(stx? x)
     (define e (stx-e x))
     (cond
       [(eq? e 'nil) 'nil]
       [(null? e) 'nil]
       [(pair? e)
        (if (nil-terminated? x)
            (let loop ([s x] [acc '()])
              (cond
                [(syntax-end? s) (reverse acc)]
                [else (loop (cdr (stx-e s))
                            (cons (stx->datum (car (stx-e s))) acc))]))
            (cons (stx->datum (car e)) (stx->datum (cdr e))))]
       [(vector? e) (for/vector ([y (in-vector e)]) (stx->datum y))]
       [else e])]
    [else x]))

(define (stx->list x)
  (and (stx? x)
       (let loop ([s x] [acc '()])
         (cond
           [(syntax-end? s) (reverse acc)]
           [(pair? (stx-e s)) (loop (cdr (stx-e s)) (cons (car (stx-e s)) acc))]
           [else #f]))))

(define syntax-list-elements stx->list)

;; ---------------------------------------------------------------------------
;; properties

(define (props-get p key default)
  (define hit (assq key p))
  (if hit (cdr hit) default))

(define (props-set p key value)
  (sort (cons (cons key value)
              (for/list ([kv (in-list p)] #:unless (eq? (car kv) key)) kv))
        (lambda (a b) (string<? (format "~s" (car a)) (format "~s" (car b))))))

(define (stx-property x key [default #f])
  (unless (stx? x) (raise-argument-error 'syntax-property "syntax?" x))
  (props-get (stx-props x) key default))

(define (stx-property-set x key value)
  (unless (stx? x) (raise-argument-error 'syntax-property-set "syntax?" x))
  (stx (stx-e x) (stx-scopes x) (stx-srcloc x)
       (props-set (stx-props x) key value)))

(define (stx-track-origin out origin)
  (stx-property-set out 'origin origin))

;; ---------------------------------------------------------------------------
;; traversal

(define (stx-map f x)
  (define (walk x)
    (unless (stx? x) (error 'stx-map "non-syntax node: ~s" x))
    (define e (stx-e x))
    (define e*
      (cond
        [(pair? e) (cons (walk (car e)) (walk (cdr e)))]
        [(vector? e) (for/vector ([y (in-vector e)]) (walk y))]
        [else e]))
    (f (stx e* (stx-scopes x) (stx-srcloc x) (stx-props x))))
  (walk x))
