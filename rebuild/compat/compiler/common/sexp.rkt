#lang racket/base

;; Shared helpers for printable s-expression data contracts.
;;
;; Two shapes are used throughout the compiler:
;;
;;   tagged list : (tag field ...)
;;   keyed record: (tag (key value) ...)
;;
;; These helpers only inspect data; they never construct or mutate contracts.
;; Reader/accessor helpers validate the keyed-record envelope and field shape
;; so malformed data fails at the boundary with a useful message instead of
;; surfacing later as an accidental list-ref/assq error.

(provide tagged-list?
         tagged-node?
         keyed-record?
         field-keys
         tagged-field
         alist-ref)

(require racket/list)

(define (tagged-list? x tag)
  (and (pair? x) (eq? (car x) tag)))

;; Fixed-position node shape: a proper tagged list of exactly `arity` fields
;; (not counting the tag).
(define (tagged-node? x tag arity)
  (and (tagged-list? x tag)
       (list? x)
       (= (length x) (add1 arity))))

(define (field-entry? x)
  (and (list? x)
       (= 2 (length x))
       (symbol? (car x))))

;; Keyed record shape: (tag (key value) ...) with unique symbol keys.
(define (keyed-record? x tag)
  (and (tagged-list? x tag)
       (let ([fields (cdr x)])
         (and (list? fields)
              (andmap field-entry? fields)
              (let ([keys (map car fields)])
                (= (length keys) (length (remove-duplicates keys))))))))

;; Return the ordered field keys of a keyed record, validating its envelope.
(define (field-keys x)
  (unless (and (pair? x) (symbol? (car x)) (keyed-record? x (car x)))
    (raise-argument-error 'field-keys "keyed-record?" x))
  (map car (cdr x)))

;; Read a field from `(tag (key value) ...)`.
(define (tagged-field x key)
  (unless (and (symbol? key)
               (pair? x)
               (symbol? (car x))
               (keyed-record? x (car x)))
    (raise-argument-error 'tagged-field
                          "keyed-record? and symbol key"
                          (list 'record x 'key key)))
  (define hit (assq key (cdr x)))
  (if hit
      (cadr hit)
      (error 'tagged-field "missing field ~a in ~s" key x)))

;; Read a key from a standard `((key . value) ...)` association list.
(define (alist-ref alist key [default #f])
  (define hit (assq key alist))
  (if hit (cdr hit) default))
