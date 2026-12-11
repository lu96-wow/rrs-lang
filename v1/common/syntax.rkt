#lang racket/base

;; 01 §2: syntax objects.
;;
;; A syntax object contains a datum-shaped tree whose interior nodes are all
;; syntax objects.  `e` is therefore one of
;;
;;   symbol | number | string | char | boolean | bytes
;;   | (cons stx stx)                  ; also improper lists
;;   | (vectorof stx)
;;
;; srcloc is `#f` or `(srcloc source start end)`.  Only the reader and
;; `datum->syntax` (in scope.rkt) may manufacture a non-#f srcloc (01 §2).

(provide
 (struct-out srcloc)
 (struct-out stx)
 stx?
 stx-e
 stx-scopes
 stx-srcloc
 stx-props
 identifier?
 stx->datum
 stx->list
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
  (and (stx? x) (symbol? (stx-e x))))

;; ---------------------------------------------------------------------------
;; conversion

(define (stx->datum x)
  (cond
    [(stx? x)
     (let ([e (stx-e x)])
       (cond
         [(pair? e) (cons (stx->datum (car e)) (stx->datum (cdr e)))]
         [(vector? e) (for/vector ([y (in-vector e)]) (stx->datum y))]
         [else e]))]
    [else x]))

(define (stx->list x)
  (and (stx? x)
       (let loop ([s x] [acc '()])
         (define e (stx-e s))
         (cond
           [(null? e) (reverse acc)]
           [(pair? e) (loop (cdr e) (cons (car e) acc))]
           [else #f]))))

;; ---------------------------------------------------------------------------
;; properties

(define (normalize-props p) (if (hash? p) p (hash)))

(define (stx-property x key [default #f])
  (unless (stx? x) (raise-argument-error 'syntax-property "syntax?" x))
  (hash-ref (normalize-props (stx-props x)) key default))

(define (stx-property-set x key value)
  (unless (stx? x) (raise-argument-error 'syntax-property-set "syntax?" x))
  (struct-copy stx x [props (hash-set (normalize-props (stx-props x)) key value)]))

;; syntax-track-origin: attach the use-site syntax as `'origin` on the
;; expansion result.  We use a separate property name plus the frozen
;; `'origin` spelling expected by 01 §10.
(define (stx-track-origin out origin)
  (stx-property-set out 'origin origin))

;; ---------------------------------------------------------------------------
;; traversal

;; Generic full-tree map.  `f` receives each node bottom-up.
(define (stx-map f x)
  (define (walk x)
    (define e (stx-e x))
    (define e*
      (cond
        [(pair? e) (cons (walk (car e)) (walk (cdr e)))]
        [(vector? e) (for/vector ([y (in-vector e)]) (walk y))]
        [else e]))
    (f (struct-copy stx x [e e*])))
  (walk x))

