#lang racket/base

;; Language and core type records, struct layouts, and one-way projection.

(provide (struct-out builtin-type)
         (struct-out bnum-type)
         (struct-out ptr-type)
         (struct-out lambda-ptr-type)
         (struct-out struct-type)
         (struct-out array-type)
         (struct-out vector-type)
         (struct-out core-type)
         (struct-out struct-field)
         (struct-out struct-decl)
         (struct-out type-definition)
         bool-type void-type never-type addr-type val-type char-type
         string-type bytes-type builtin-type-name
         make-bnum-type make-ptr-type make-lambda-ptr-type
         make-struct-type make-array-type make-vector-type
         make-core-type
         type? type=? type-bnum? type-bool? type-void? type-never?
         type-addr? type-val? type-char? type-string? type-bytes?
         type-ptr? type-lambda-ptr? type-struct? type-array? type-vector?
         type-builtin? type-aggregate? type-value? type-register-allocatable?
         type->string type->core-type core-type? core-type=?
         core-type->string
         builtin-type-lookup builtin-type-name?
         type-size type-align type-field-offset
         align-up
         make-struct-field make-struct-decl make-type-definition)

(require racket/list
         racket/string
         "info/id.rkt"
         "info/srcloc.rkt")

;; ---------------------------------------------------------------------------
;; language types

(struct builtin-type (name) #:transparent)
(struct bnum-type (width signed?) #:transparent)
(struct ptr-type (pointee) #:transparent)
(struct lambda-ptr-type (params ret) #:transparent)
(struct struct-type (type-id) #:transparent)
(struct array-type (elem n) #:transparent)
(struct vector-type (elem n) #:transparent)

(define bool-type (builtin-type 'bool))
(define void-type (builtin-type 'void))
(define never-type (builtin-type 'never))
(define addr-type (builtin-type 'addr))
(define val-type (builtin-type 'val))
(define char-type (builtin-type 'char))
(define string-type (builtin-type 'string))
(define bytes-type (builtin-type 'bytes))

(define (make-bnum-type width signed?) (bnum-type width signed?))
(define (make-ptr-type pointee) (ptr-type pointee))
(define (make-lambda-ptr-type params ret) (lambda-ptr-type params ret))
(define (make-struct-type tid) (struct-type tid))
(define (make-array-type elem n) (array-type elem n))
(define (make-vector-type elem n) (vector-type elem n))

(define builtin-table
  (list (cons 'b8 (bnum-type 8 #f))
        (cons 'b16 (bnum-type 16 #f))
        (cons 'b32 (bnum-type 32 #f))
        (cons 'b64 (bnum-type 64 #f))
        (cons 's8 (bnum-type 8 #t))
        (cons 's16 (bnum-type 16 #t))
        (cons 's32 (bnum-type 32 #t))
        (cons 's64 (bnum-type 64 #t))
        (cons 'bool bool-type)
        (cons 'void void-type)
        (cons 'never never-type)
        (cons 'addr addr-type)
        (cons 'val val-type)
        (cons 'char char-type)
        (cons 'string string-type)
        (cons 'bytes bytes-type)
        (cons 'bytevector bytes-type)))

(define (builtin-type-lookup s)
  (cond
    [(assq s builtin-table) => cdr]
    [else #f]))

(define (builtin-type-name? s) (and (assq s builtin-table) #t))

(define (type-builtin? t) (builtin-type? t))
(define (type-bnum? t) (bnum-type? t))
(define (type-bool? t) (and (builtin-type? t) (eq? (builtin-type-name t) 'bool)))
(define (type-void? t) (and (builtin-type? t) (eq? (builtin-type-name t) 'void)))
(define (type-never? t) (and (builtin-type? t) (eq? (builtin-type-name t) 'never)))
(define (type-addr? t) (and (builtin-type? t) (eq? (builtin-type-name t) 'addr)))
(define (type-val? t) (and (builtin-type? t) (eq? (builtin-type-name t) 'val)))
(define (type-char? t) (and (builtin-type? t) (eq? (builtin-type-name t) 'char)))
(define (type-string? t) (and (builtin-type? t) (eq? (builtin-type-name t) 'string)))
(define (type-bytes? t) (and (builtin-type? t) (eq? (builtin-type-name t) 'bytes)))
(define (type-ptr? t) (ptr-type? t))
(define (type-lambda-ptr? t) (lambda-ptr-type? t))
(define (type-struct? t) (struct-type? t))
(define (type-array? t) (array-type? t))
(define (type-vector? t) (vector-type? t))

(define (type? t)
  (or (builtin-type? t) (bnum-type? t) (ptr-type? t)
      (lambda-ptr-type? t) (struct-type? t)
      (array-type? t) (vector-type? t)))

(define (type=? a b) (equal? a b))

(define (type-aggregate? t)
  (or (struct-type? t) (array-type? t) (vector-type? t)))

(define (type-value? t) (type-val? t))

(define (type-register-allocatable? t)
  (or (bnum-type? t) (ptr-type? t) (lambda-ptr-type? t)
      (and (builtin-type? t)
           (memq (builtin-type-name t)
                 '(bool addr char string bytes val)))))

(define (type->string t)
  (cond
    [(builtin-type? t) (symbol->string (builtin-type-name t))]
    [(bnum-type? t)
     (format "~a~a" (if (bnum-type-signed? t) "s" "b") (bnum-type-width t))]
    [(ptr-type? t) (format "(ptr ~a)" (type->string (ptr-type-pointee t)))]
    [(lambda-ptr-type? t)
     (format "(lambda-ptr (~a) ~a)"
             (string-join (map type->string (lambda-ptr-type-params t)) " ")
             (type->string (lambda-ptr-type-ret t)))]
    [(struct-type? t) (format "(struct ~a)" (type-id->datum (struct-type-type-id t)))]
    [(array-type? t)
     (format "(array ~a ~a)" (type->string (array-type-elem t)) (array-type-n t))]
    [(vector-type? t)
     (format "(vector ~a ~a)" (type->string (vector-type-elem t)) (vector-type-n t))]
    [else (format "~s" t)]))

;; one-way language -> core type projection
(define (type->core-type t)
  (cond
    [(type-char? t) (core-type 'bnum (list 32 #f))]
    [(or (type-string? t) (type-bytes? t))
     (core-type 'ptr (list (core-type 'bnum (list 8 #f))))]
    [(type-vector? t)
     (core-type 'array (list (type->core-type (vector-type-elem t))
                             (vector-type-n t)))]
    [(type-array? t)
     (core-type 'array (list (type->core-type (array-type-elem t))
                             (array-type-n t)))]
    [(type-ptr? t)
     (core-type 'ptr (list (type->core-type (ptr-type-pointee t))))]
    [(type-lambda-ptr? t)
     (core-type 'lambda-ptr
                (list (map type->core-type (lambda-ptr-type-params t))
                      (type->core-type (lambda-ptr-type-ret t))))]
    [(type-struct? t)
     (core-type 'struct (list (struct-type-type-id t) #f #f))]
    [(type-bnum? t) (core-type 'bnum (list (bnum-type-width t) (bnum-type-signed? t)))]
    [(type-builtin? t)
     (case (builtin-type-name t)
       [(void) (core-type 'void '())]
       [(never) (core-type 'never '())]
       [(bool) (core-type 'bool '())]
       [(addr) (core-type 'addr '())]
       [(val) (core-type 'val '())]
       [else (core-type (builtin-type-name t) '())])]
    [else (error 'type->core-type "unknown type: ~s" t)]))

;; ---------------------------------------------------------------------------
;; core types

(struct core-type (kind fields) #:transparent)

(define (make-core-type kind [fields '()]) (core-type kind fields))
(define (core-type=? a b) (equal? a b))

(define (core-type->string t)
  (define k (core-type-kind t))
  (define f (core-type-fields t))
  (case k
    [(bnum) (format "~a~a" (if (and (pair? f) (cadr f)) "s" "b") (car f))]
    [(ptr) (format "(ptr ~a)" (core-type->string (car f)))]
    [(array) (format "(array ~a ~a)" (core-type->string (car f)) (cadr f))]
    [(lambda-ptr)
     (format "(lambda-ptr (~a) ~a)"
             (string-join (map core-type->string (car f)) " ")
             (core-type->string (cadr f)))]
    [(struct) (format "(struct ~a ~a ~a)" (car f) (cadr f) (caddr f))]
    [else (format "~a" k)]))

;; ---------------------------------------------------------------------------
;; struct layouts and layout helpers

(struct struct-field (id type offset srcloc origin) #:transparent)
(struct struct-decl (type-id size align fields srcloc origin) #:transparent)
(struct type-definition (id type srcloc origin) #:transparent)

(define (make-struct-field id type offset srcloc origin)
  (struct-field id type offset srcloc origin))
(define (make-struct-decl type-id size align fields srcloc origin)
  (struct-decl type-id size align fields srcloc origin))
(define (make-type-definition id type srcloc origin)
  (type-definition id type srcloc origin))

(define (align-up n a)
  (if (or (not a) (zero? a)) n (* a (quotient (+ n (sub1 a)) a))))

(define (find-struct-layout tid layouts)
  (cond
    [(procedure? layouts) (layouts tid)]
    [(hash? layouts) (hash-ref layouts tid #f)]
    [(list? layouts) (findf (lambda (sd) (equal? (struct-decl-type-id sd) tid)) layouts)]
    [else #f]))

(define (type-align t [layouts #f])
  (cond
    [(bnum-type? t) (min 8 (quotient (bnum-type-width t) 8))]
    [(type-char? t) 4]
    [(type-bool? t) 1]
    [(or (type-addr? t) (type-val? t) (type-string? t) (type-bytes? t)
         (type-ptr? t) (type-lambda-ptr? t))
     8]
    [(type-array? t) (type-align (array-type-elem t) layouts)]
    [(type-vector? t) (type-align (vector-type-elem t) layouts)]
    [(type-struct? t)
     (define sd (find-struct-layout (struct-type-type-id t) layouts))
     (if sd (max 1 (struct-decl-align sd))
         (error 'type-align "unknown struct layout for ~s" t))]
    [else (error 'type-align "no alignment for ~s" t)]))

(define (type-size t [layouts #f])
  (cond
    [(bnum-type? t) (quotient (bnum-type-width t) 8)]
    [(type-bool? t) 1]
    [(type-char? t) 4]
    [(or (type-addr? t) (type-val? t) (type-string? t) (type-bytes? t)
         (type-ptr? t) (type-lambda-ptr? t))
     8]
    [(type-array? t)
     (define elem (array-type-elem t))
     (* (align-up (type-size elem layouts) (type-align elem layouts))
        (array-type-n t))]
    [(type-vector? t)
     (define elem (vector-type-elem t))
     (* (align-up (type-size elem layouts) (type-align elem layouts))
        (vector-type-n t))]
    [(type-struct? t)
     (define sd (find-struct-layout (struct-type-type-id t) layouts))
     (if sd (struct-decl-size sd)
         (error 'type-size "unknown struct layout for ~s" t))]
    [else (error 'type-size "no size for ~s" t)]))

(define (type-field-offset struct-t field-id-or-key layouts)
  (define tid (struct-type-type-id struct-t))
  (define sd (find-struct-layout tid layouts))
  (and sd
       (let ([f (findf (lambda (fld)
                         (or (equal? (struct-field-id fld) field-id-or-key)
                             (equal? (field-id-key (struct-field-id fld))
                                     field-id-or-key)))
                       (struct-decl-fields sd))])
         (and f (struct-field-offset f)))))
