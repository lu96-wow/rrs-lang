#lang racket/base

;; Syntax objects.
;;
;; A syntax object wraps a datum-shaped tree whose interior nodes are syntax
;; objects.  `e` is therefore
;;
;;   symbol | number | string | char | boolean | bytes
;;   | (cons stx stx)          ; list spine; lists end in the `nil` atom
;;   | (vectorof stx)
;;
;; `nil` is the empty list: a list's final cdr is a syntax object whose `e` is
;; the symbol `nil`.  `'()` (the host empty list) is accepted as an alias while
;; old producers are migrated, but new constructors always use `nil`.
;;
;; `scopes` is a scope-set (see scope.rkt).  `srcloc` is #f or (srcloc source
;; start end).  Only the reader and `datum->syntax` may manufacture a non-#f
;; srcloc.

(provide
 (struct-out srcloc)
 (struct-out stx)
 stx?
 stx-e
 stx-scopes
 stx-srcloc
 stx-props
 identifier?
 syntax-nil?
 syntax-end?
 make-syntax-nil
 stx->datum
 stx->list
 syntax-list-elements
 stx-property
 stx-property-set
 stx-track-origin
 stx-map)

(require racket/list)

(struct srcloc (source start end) #:transparent
  #:property prop:custom-write
  (lambda (loc port mode)
    (if (srcloc? loc)
        (fprintf port "#<srcloc:~a:~a-~a>"
                 (or (srcloc-source loc) '?) (srcloc-start loc) (srcloc-end loc))
        (display "#f" port))))

(struct stx (e scopes srcloc props) #:transparent
  #:property prop:custom-write
  (lambda (x port mode)
    (if (stx? x)
        (fprintf port "#<syntax:~s>" (stx->datum x))
        (display x port))))

(define (identifier? x)
  ;; `nil` is the empty list, not an identifier, even though it is a symbol.
  (and (stx? x) (symbol? (stx-e x)) (not (eq? (stx-e x) 'nil))))

;; The canonical empty list.
(define (syntax-nil? x)
  (and (stx? x) (eq? (stx-e x) 'nil)))

;; A list terminator: `nil` (new) or host `'()` (old producers).
(define (syntax-end? x)
  (and (stx? x)
       (let ([e (stx-e x)])
         (or (eq? e 'nil) (null? e)))))

(define (make-syntax-nil scopes loc [props (hash)])
  (stx 'nil scopes loc props))

;; ---------------------------------------------------------------------------
;; conversion

;; Host view of a datum: a nil-terminated chain becomes a host proper list,
;; and the empty list is `nil`.  The syntax spine itself is not changed.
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

(define (normalize-props p) (if (hash? p) p (hash)))

(define (stx-property x key [default #f])
  (unless (stx? x) (raise-argument-error 'syntax-property "syntax?" x))
  (hash-ref (normalize-props (stx-props x)) key default))

(define (stx-property-set x key value)
  (unless (stx? x) (raise-argument-error 'syntax-property-set "syntax?" x))
  (struct-copy stx x [props (hash-set (normalize-props (stx-props x)) key value)]))

(define (stx-track-origin out origin)
  (stx-property-set out 'origin origin))

;; ---------------------------------------------------------------------------
;; traversal

;; Generic full-tree map.  `f` receives each node bottom-up.
(define (stx-map f x)
  (define (walk x)
    (unless (stx? x) (error 'stx-map "non-syntax node: ~s" x))
    (define e (stx-e x))
    (define e*
      (cond
        [(pair? e) (cons (walk (car e)) (walk (cdr e)))]
        [(vector? e) (for/vector ([y (in-vector e)]) (walk y))]
        [else e]))
    (f (struct-copy stx x [e e*])))
  (walk x))
