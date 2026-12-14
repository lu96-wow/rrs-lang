#lang racket/base

;; rt frontend types.
;;
;; Frontend types are printable s-exp data.  They preserve language identity:
;; `char`, `string`, `bytes` and `(ptr τ)`/`struct`/`array`/`vector` are all
;; distinct at the source level.  Type checking projects them to a check core;
;; lowering projects them to the minimal core/backend type view.
;;
;;   τ ::= (bnum width signed?)
;;       | bool | void | never | addr | val
;;       | char | string | bytes
;;       | (ptr τ)
;;       | (lambda-ptr fun-key)
;;       | (struct type-key)
;;       | (array τ n)
;;       | (vector τ n)
;;
;; `struct`/`array`/`vector` are value aggregates.  `char` is a 4-byte raw
;; Unicode scalar value.  `string` is an immutable UTF-8 string handle and
;; `bytes` is a mutable bytevector handle; both are 8-byte raw values in the
;; frontend storage model.

(provide
 type?
 check-core? check-core-equal?
 type->check-core type->lower-type
 type->string
 type-bnum? type-int?
 type-bool? type-void? type-never? type-addr? type-val?
 type-char? type-string? type-bytes?
 type-ptr? type-lambda-ptr? type-struct? type-array? type-vector?
 type-scalar? type-aggregate? type-value?
 type-register-allocatable?
 type-size type-align type-field-offset
 check-bnum? check-bnum-width check-bnum-signed?
 make-bnum make-ptr make-array make-vector
 bool-type void-type never-type addr-type val-type char-type string-type bytes-type
 bnum-type-named
 int-type-by-name
 builtin-type-table
 builtin-type-name?)

(require racket/list)

(define bnum-type-named
  (lambda (name)
    (case name
      [(b8) (make-bnum 8 #f)] [(b16) (make-bnum 16 #f)]
      [(b32) (make-bnum 32 #f)] [(b64) (make-bnum 64 #f)]
      [(s8) (make-bnum 8 #t)] [(s16) (make-bnum 16 #t)]
      [(s32) (make-bnum 32 #t)] [(s64) (make-bnum 64 #t)]
      [else #f])))

(define (make-bnum width signed?) (list 'bnum width (and signed? #t)))
(define (make-ptr pointee) (list 'ptr pointee))
(define (make-array elem n) (list 'array elem n))
(define (make-vector elem n) (list 'vector elem n))

(define bool-type 'bool)
(define void-type 'void)
(define never-type 'never)
(define addr-type 'addr)
(define val-type 'val)
(define char-type 'char)
(define string-type 'string)
(define bytes-type 'bytes)

(define builtin-type-table
  (list (cons 'b8 (make-bnum 8 #f))
        (cons 'b16 (make-bnum 16 #f))
        (cons 'b32 (make-bnum 32 #f))
        (cons 'b64 (make-bnum 64 #f))
        (cons 's8 (make-bnum 8 #t))
        (cons 's16 (make-bnum 16 #t))
        (cons 's32 (make-bnum 32 #t))
        (cons 's64 (make-bnum 64 #t))
        (cons 'bool 'bool)
        (cons 'void 'void)
        (cons 'never 'never)
        (cons 'addr 'addr)
        (cons 'val 'val)
        (cons 'char 'char)
        (cons 'string 'string)
        (cons 'bytes 'bytes)
        ;; `bytevector` is accepted as an alias of `bytes`.
        (cons 'bytevector 'bytes)))

(define (builtin-type-name? s) (and (assq s builtin-type-table) #t))

(define (int-type-by-name name)
  (or (bnum-type-named name)
      (error 'rt-types "unknown integer type ~a" name)))

(define (type-bnum? t) (and (pair? t) (eq? (car t) 'bnum)))
(define (type-int? t) (type-bnum? t))
(define (type-bool? t) (eq? t 'bool))
(define (type-void? t) (eq? t 'void))
(define (type-never? t) (eq? t 'never))
(define (type-addr? t) (eq? t 'addr))
(define (type-val? t) (eq? t 'val))
(define (type-char? t) (eq? t 'char))
(define (type-string? t) (eq? t 'string))
(define (type-bytes? t) (eq? t 'bytes))
(define (type-ptr? t) (and (pair? t) (eq? (car t) 'ptr)))
(define (type-lambda-ptr? t) (and (pair? t) (eq? (car t) 'lambda-ptr)))
(define (type-struct? t) (and (pair? t) (eq? (car t) 'struct)))
(define (type-array? t) (and (pair? t) (eq? (car t) 'array)))
(define (type-vector? t) (and (pair? t) (eq? (car t) 'vector)))

(define (type? t)
  (or (memq t '(bool void never addr val char string bytes))
      (and (pair? t)
           (memq (car t) '(bnum ptr lambda-ptr struct array vector)))))

(define (type-scalar? t)
  (or (type-bnum? t) (type-ptr? t) (type-lambda-ptr? t)
      (memq t '(bool addr val char string bytes))))

(define (type-aggregate? t)
  (or (type-struct? t) (type-array? t) (type-vector? t)))

(define (type-value? t) (eq? t 'val))

(define (type-register-allocatable? t)
  (or (type-bnum? t) (type-ptr? t) (type-lambda-ptr? t)
      (memq t '(bool addr char string bytes))))

;; ---------------------------------------------------------------------------
;; checking core

(define (check-bnum? t) (and (pair? t) (eq? (car t) 'bnum)))
(define (check-bnum-width t) (cadr t))
(define (check-bnum-signed? t) (caddr t))

;; Type checking uses a projection that keeps the language distinctions that
;; matter for typing (including char/string/bytes), while keeping core bnum,
;; ptr, lambda-ptr, struct and aggregate identity.
(define (type->check-core t) t)

(define (check-core? x) (type? x))

(define (check-core-equal? a b) (equal? a b))

;; Lowering projection to the current backend's minimal type view:
;;   char          -> b32 (unsigned codepoint)
;;   string/bytes  -> (ptr b8) (raw 8-byte handle/address)
;;   vector        -> array layout (elements in declaration order)
(define (type->lower-type t)
  (cond
    [(type-char? t) (make-bnum 32 #f)]
    [(or (type-string? t) (type-bytes? t)) (make-ptr (make-bnum 8 #f))]
    [(type-vector? t) (make-array (type->lower-type (cadr t)) (caddr t))]
    [(type-array? t) (make-array (type->lower-type (cadr t)) (caddr t))]
    [(type-ptr? t) (make-ptr (type->lower-type (cadr t)))]
    [else t]))

;; ---------------------------------------------------------------------------
;; layout

(define (align-up n a)
  (if (or (not a) (zero? a)) n (* a (quotient (+ n (sub1 a)) a))))

(define (struct-decl-for key structs)
  (findf (lambda (s)
           (and (pair? s) (eq? (car s) 'struct-decl)
                (equal? (list-ref s 1) key)))
         structs))

(define (type-align* t structs)
  (cond
    [(type-bnum? t) (min 8 (quotient (cadr t) 8))]
    [(memq t '(bool char)) (if (eq? t 'bool) 1 4)]
    [(memq t '(addr val string bytes)) 8]
    [(type-ptr? t) 8]
    [(type-lambda-ptr? t) 8]
    [(type-array? t) (type-align* (list-ref t 1) structs)]
    [(type-vector? t) (type-align* (list-ref t 1) structs)]
    [(type-struct? t)
     (define sd (struct-decl-for (list-ref t 1) structs))
     (if sd
         (max 1 (list-ref sd 3))
         (error 'rt-types "unknown struct layout for ~s" t))]
    [else (error 'rt-types "no alignment for ~s" t)]))

(define (type-size* t structs)
  (cond
    [(type-bnum? t) (quotient (cadr t) 8)]
    [(eq? t 'bool) 1]
    [(eq? t 'char) 4]
    [(memq t '(addr val string bytes)) 8]
    [(type-ptr? t) 8]
    [(type-lambda-ptr? t) 8]
    [(type-array? t)
     (define elem (list-ref t 1))
     (define n (list-ref t 2))
     (define stride (align-up (type-size* elem structs)
                              (type-align* elem structs)))
     (* stride n)]
    [(type-vector? t)
     (define elem (list-ref t 1))
     (define n (list-ref t 2))
     (define stride (align-up (type-size* elem structs)
                              (type-align* elem structs)))
     (* stride n)]
    [(type-struct? t)
     (define sd (struct-decl-for (list-ref t 1) structs))
     (if sd
         (list-ref sd 2)
         (error 'rt-types "unknown struct layout for ~s" t))]
    [else (error 'rt-types "no size for ~s" t)]))

(define (type-size t [structs '()])
  (type-size* t structs))

(define (type-align t [structs '()])
  (type-align* t structs))

(define (type-field-offset struct-type field-key structs)
  (define sd (struct-decl-for (list-ref struct-type 1) structs))
  (and sd
       (let ([p (findf (lambda (f) (equal? (car f) field-key))
                       (list-ref sd 4))])
         (and p (cadr p)))))

(define (type->string t)
  (cond
    [(symbol? t) (symbol->string t)]
    [(type-bnum? t)
     (format "~a~a" (if (caddr t) "s" "b") (cadr t))]
    [(type-ptr? t) (format "(ptr ~a)" (type->string (cadr t)))]
    [(type-lambda-ptr? t) (format "(lambda-ptr ~a)" (type->string (cadr t)))]
    [(type-struct? t) (format "(struct ~s)" (cadr t))]
    [(type-array? t) (format "(array ~a ~a)" (type->string (cadr t)) (caddr t))]
    [(type-vector? t) (format "(vector ~a ~a)" (type->string (cadr t)) (caddr t))]
    [else (format "~s" t)]))
