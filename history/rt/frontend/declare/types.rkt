#lang racket/base

;; rt type-expression and struct/layout-struct declaration parsing.

(provide parse-type-syntax
         parse-struct-form)

(require racket/list
         racket/match
         "../../compiler/common/api.rkt"
         "../datum.rkt"
         "../types.rkt"
         "../names.rkt"
         "../errors.rkt")

;; ---------------------------------------------------------------------------
;; type expression parser

(define (type-contains-val? t)
  (or (eq? t 'val)
      (and (pair? t)
           (memq (car t) '(array vector))
           (type-contains-val? (cadr t)))))

(define (check-no-val-aggregate! t form src)
  (when (type-contains-val? t)
    (rt-fail 'rt-declare
             "val cannot be a struct field or array/vector element"
             (stx->datum form) src)))

(define (parse-type-syntax form lookup-type-key type-env fun-by-key world
                            [fun-signature-of #f])
  (define src (syntax-src form))
  (cond
    [(identifier? form)
     (define name (stx-e form))
     (cond
       [(assq name builtin-type-table) => cdr]
       [else
        (define key (lookup-type-key form))
        (cond
          [(and key (hash-has-key? type-env key)) (hash-ref type-env key)]
          [else
           (rt-fail 'rt-declare (format "unknown type: ~a" name)
                    (stx->datum form) src)])])]
    [(pair? (stx-e form))
     (define e (syntax-list-elements form))
     (define head (and e (identifier? (car e)) (stx-e (car e))))
     (case head
       [(array vector)
        (match e
          [(list _ elem n)
           (define n* (stx-e n))
           (unless (exact-nonnegative-integer? n*)
             (rt-fail 'rt-declare
                      (format "~a length must be a literal nonnegative integer" head)
                      (stx->datum n) (syntax-src n)))
           (define elem* (parse-type-syntax elem lookup-type-key type-env
                                            fun-by-key world fun-signature-of))
           (check-no-val-aggregate! elem* elem (syntax-src elem))
           (if (eq? head 'vector)
               (make-vector elem* n*)
               (make-array elem* n*))]
          [_ (rt-fail 'rt-declare (format "bad ~a type" head)
                      (stx->datum form) src)])]
       [(ptr)
        (match e
          [(list _ target)
           (make-ptr (parse-type-syntax target lookup-type-key type-env
                                         fun-by-key world fun-signature-of))]
          [_ (rt-fail 'rt-declare "bad ptr type" (stx->datum form) src)])]
       [(lambda-ptr)
        (match e
          [(list _ fname)
           (unless (identifier? fname)
             (rt-fail 'rt-declare "lambda-ptr target must be a function name or signature"
                      (stx->datum fname) (syntax-src fname)))
           (define b (resolve world fname phase-runtime 'value (lambda (_p _s _n) #f)))
           (define payload (and (binding? b) (binding-payload b)))
           (unless (and payload (rt-procedure-binding? payload))
             (rt-fail 'rt-declare
                      (format "lambda-ptr target is not a function: ~a"
                              (stx->datum fname))
                      (stx->datum form) src))
           (define key (rt-binding-key payload))
           (define sig (and fun-signature-of (fun-signature-of key)))
           (unless sig
             (rt-fail 'rt-declare "lambda-ptr target is not a known function"
                      (stx->datum form) src))
           (list 'lambda-ptr (car sig) (cadr sig))]
          [(list _ params ret)
           (define pforms (syntax-list-elements params))
           (unless (list? pforms)
             (rt-fail 'rt-declare
                      "lambda-ptr parameters must be a type list"
                      (stx->datum form) src))
           (define ptypes
             (for/list ([p (in-list pforms)])
               (parse-type-syntax p lookup-type-key type-env
                                  fun-by-key world fun-signature-of)))
           (define rtype
             (parse-type-syntax ret lookup-type-key type-env
                                fun-by-key world fun-signature-of))
           (list 'lambda-ptr ptypes rtype)]
          [_ (rt-fail 'rt-declare "bad lambda-ptr type" (stx->datum form) src)])]
       [else (rt-fail 'rt-declare "bad type expression" (stx->datum form) src)])]
    [else (rt-fail 'rt-declare "bad type expression" (stx->datum form) src)]))

;; ---------------------------------------------------------------------------
;; struct declarations

(define (parse-struct-form f name key lookup-type-key type-env
                           fun-by-key structs world
                           [fun-signature-of #f])
  (define e (syntax-list-elements f))
  (define src (syntax-src f))
  (case (stx-e (car e))
    [(struct)
     (define fields-syn (syntax-list-elements (caddr e)))
     (define fields
       (for/list ([fld (in-list fields-syn)])
         (match (syntax-list-elements fld)
           [(list fname ftype)
            (unless (identifier? fname)
              (rt-fail 'rt-declare "field name must be an identifier"
                       (stx->datum fname) (syntax-src fname)))
            (define ft (parse-type-syntax ftype lookup-type-key type-env fun-by-key world fun-signature-of))
            (check-no-val-aggregate! ft fld (syntax-src ftype))
            (list (make-field-key fname) ft)]
           [_ (rt-fail 'rt-declare "struct field must be (name type)"
                       (stx->datum fld) (syntax-src fld) )])))
     (check-duplicate-fields! fields f src)
     (define-values (laid size align)
       (auto-layout fields structs))
     (define t (list 'struct key))
     (values t (make-struct-decl key size align laid))]
    [(layout-struct)
     (define opts (cddr e))
     (define size-opt (findf (lambda (o) (eq? (syntax-head-symbol o) 'size)) opts))
     (define align-opt (findf (lambda (o) (eq? (syntax-head-symbol o) 'align)) opts))
     (define fields-form
       (findf (lambda (o)
                (define oe (syntax-list-elements o))
                (and oe (list? (stx-e (car oe)))))
              opts))
     (unless (and size-opt align-opt fields-form)
       (rt-fail 'rt-declare "layout-struct needs (size n) (align n) and fields"
                (stx->datum f) src))
     (define size (stx-e (cadr (syntax-list-elements size-opt))))
     (define align (stx-e (cadr (syntax-list-elements align-opt))))
     (define fields
       (for/list ([fld (in-list (syntax-list-elements fields-form))])
         (match (syntax-list-elements fld)
           [(list fname ftype off)
            (unless (and (identifier? fname) (exact-nonnegative-integer? (stx-e off)))
              (rt-fail 'rt-declare "layout field must be (name type offset)"
                       (stx->datum fld) (syntax-src fld)))
            (define ft (parse-type-syntax ftype lookup-type-key type-env fun-by-key world fun-signature-of))
            (check-no-val-aggregate! ft fld (syntax-src ftype))
            (list (make-field-key fname) ft (stx-e off))]
           [_ (rt-fail 'rt-declare "layout field must be (name type offset)"
                       (stx->datum fld) (syntax-src fld))])))
     (check-duplicate-fields! fields f src)
     (define laid
       (for/list ([fld (in-list fields)])
         (define ft (cadr fld))
         (define a (type-align ft structs))
         (define off (caddr fld))
         (unless (zero? (modulo off a))
           (rt-fail 'rt-declare "layout field offset is not aligned"
                    (stx->datum f) src))
         (list (car fld) off ft)))
     (define end (for/fold ([m 0]) ([fld (in-list laid)])
                   (max m (+ (list-ref fld 1)
                             (type-size (list-ref fld 2) structs)))))
     ;; Explicit layout fields must not overlap each other.
     (let ([sorted (sort laid < #:key cadr)])
       (let loop ([fs sorted] [prev-end 0])
         (when (pair? fs)
           (define fld (car fs))
           (define off (cadr fld))
           (define fsize (type-size (caddr fld) structs))
           (when (< off prev-end)
             (rt-fail 'rt-declare "layout-struct fields overlap"
                      (stx->datum f) src))
           (loop (cdr fs) (+ off fsize)))))
     (unless (and (exact-positive-integer? size) (exact-positive-integer? align)
                  (>= align (apply max 1 (map (lambda (x) (type-align (caddr x) structs)) laid)))
                  (<= end size))
       (rt-fail 'rt-declare "invalid layout-struct size/align/fields"
                (stx->datum f) src))
     (define t (list 'struct key))
     (values t (make-struct-decl key size align laid))]
    [else (rt-fail 'rt-declare "bad struct form" (stx->datum f) src)]))

(define (check-duplicate-fields! fields form src)
  (define seen (make-hash))
  (for ([fld (in-list fields)])
    (define k (car fld))
    (when (hash-has-key? seen k)
      (rt-fail 'rt-declare "duplicate field name" (stx->datum form) src))
    (hash-set! seen k #t)))

(define (auto-layout fields structs)
  (define-values (laid end max-align)
    (for/fold ([out '()] [cur 0] [align 1]) ([fld (in-list fields)])
      (define ft (cadr fld))
      (define a (max 1 (type-align ft structs)))
      (define off (let ([r (modulo cur a)])
                    (if (zero? r) cur (+ cur (- a r)))))
      (values (append out (list (list (car fld) off ft)))
              (+ off (type-size ft structs))
              (max align a))))
  (define size (let ([r (modulo end max-align)])
                 (if (zero? r) end (+ end (- max-align r)))))
  (values laid size max-align))
