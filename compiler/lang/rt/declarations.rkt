#lang racket/base

;; rt declarations, binding identities, layout records and init kinds.
;;
;; This layer owns stable IDs (module binding, type, field, function, global)
;; and struct layout validation.  Names are retained only for diagnostics and
;; source-facing export keys; downstream passes use IDs/labels.

(provide
 (struct-out binding-id)
 (struct-out type-id)
 (struct-out field-id)
 (struct-out rt-binding)
 (struct-out module-export)
 (struct-out module-import)
 (struct-out binding-decl-function)
 (struct-out binding-decl-global)
 (struct-out binding-decl-type)
 (struct-out param-decl)
 (struct-out field-decl)
 (struct-out struct-decl)
 (struct-out function-decl)
 (struct-out global-decl)
 (struct-out declared-module)
 (struct-out declared-program)
 binding-id=?
 binding-id->symbol
 type-scope-subset?
 resolve-scoped
 type-id=?
 field-id=?
 init-kind?
 init-kind->symbol
 init-kind-static-bytes
 init-kind-loader-zero
 init-kind-runtime-init
 init-kind-undefined
 label-function
 label-global
 label-module-init
 label-call-desc
 compute-natural-layout
 validate-explicit-layout
 layout-lookup-from-structs
 layout-pair-of-struct-decl
 field-type-size/align)

(require racket/list
         racket/string
         "../../common/api.rkt"
         "diagnostic.rkt"
         "types.rkt")

;; ---------------------------------------------------------------------------
;; identifiers and init kinds

(struct binding-id (path phase symbol) #:transparent)

(define (binding-id=? a b)
  (and (binding-id? a)
       (binding-id? b)
       (module-path=? (binding-id-path a) (binding-id-path b))
       (eq? (binding-id-phase a) (binding-id-phase b))
       (eq? (binding-id-symbol a) (binding-id-symbol b))))

(define (path-dense-string p)
  (define path (datum->module-path p))
  (string-join
   (cons (if (module-path-absolute? path) "abs" "rel")
         (for/list ([c (in-list (module-path-components path))])
           (symbol->string c)))
   "_"))

(define (binding-id->symbol id)
  (unless (binding-id? id)
    (raise-argument-error 'binding-id->symbol "binding-id?" id))
  (string->symbol
   (format "~a__~a__~a"
           (path-dense-string (binding-id-path id))
           (binding-id-phase id)
           (binding-id-symbol id))))

(struct type-id (binding) #:transparent)

(define (type-id=? a b)
  (and (type-id? a)
       (type-id? b)
       (binding-id=? (type-id-binding a) (type-id-binding b))))

(struct field-id (owner name) #:transparent)

(define (field-id=? a b)
  (and (field-id? a)
       (field-id? b)
       (type-id=? (field-id-owner a) (field-id-owner b))
       (eq? (field-id-name a) (field-id-name b))))

(define init-kind-static-bytes 'static-bytes)
(define init-kind-loader-zero 'loader-zero)
(define init-kind-runtime-init 'runtime-init)
(define init-kind-undefined 'undefined)

(define (init-kind? k)
  (memq k (list init-kind-static-bytes
                init-kind-loader-zero
                init-kind-runtime-init
                init-kind-undefined)))

(define (init-kind->symbol k)
  (unless (init-kind? k)
    (raise-argument-error 'init-kind->symbol "init-kind?" k))
  k)

(define (label-function binding-id) (format "rt_fn_~a" (binding-id->symbol binding-id)))
(define (label-global binding-id) (format "rt_global_~a" (binding-id->symbol binding-id)))
(define (label-module-init path) (format "rt_module_init_~a" (path-dense-string path)))
(define (label-call-desc fn-id) (format "rt_call_desc_~a" fn-id))

;; ---------------------------------------------------------------------------
;; binding and declaration records

(struct binding-decl-function (params ret) #:transparent)
(struct binding-decl-global (type init-kind) #:transparent)
(struct binding-decl-type (type-id) #:transparent)

(struct rt-binding (id name decl origin source-path space scopes loc) #:transparent)
(struct module-export (space name binding loc) #:transparent)
(struct module-import (space name binding loc) #:transparent)

(define (type-scope-subset? binder-scopes ref-scopes)
  (and (scope-set? binder-scopes)
       (scope-set? ref-scopes)
       (ids-subset? (scope-set-ids binder-scopes)
                    (scope-set-ids ref-scopes))))

;; Candidates is a list of (list name scopes payload), in outer-to-inner /
;; earlier-to-later order.  Resolve an identifier by choosing the unique
;; candidate whose binder scope-set is a maximal subset of the reference's
;; scope-set.  Returns (values payload status) with status 'found, 'missing,
;; or 'ambiguous.
(define (resolve-scoped candidates id)
  (unless (identifier? id)
    (raise-argument-error 'resolve-scoped "identifier?" id))
  (define sym (stx-e id))
  (define ref-scopes (stx-scopes id))
  (define hits
    (for/list ([cand (in-list candidates)]
               #:when (and (eq? (car cand) sym)
                           (type-scope-subset? (cadr cand) ref-scopes)))
      cand))
  (cond
    [(null? hits) (values #f 'missing)]
    [else
     (define max-count
       (apply max (for/list ([c (in-list hits)])
                    (scope-set-count (cadr c)))))
     (define best
       (for/list ([c (in-list hits)]
                  #:when (= max-count (scope-set-count (cadr c))))
         c))
     ;; If all best candidates have the same scope set, the later (inner)
     ;; binding shadows the earlier one.  Otherwise resolution is ambiguous.
     (define scopes0 (cadr (car best)))
     (cond
       [(for/and ([c (in-list best)])
                 (scope-set=? scopes0 (cadr c)))
        (values (caddr (last best)) 'found)]
       [else (values #f 'ambiguous)])]))

(struct param-decl (index id name type scopes loc) #:transparent)

(struct field-decl (id name type offset loc) #:transparent)

;; layout-kind is `natural` or `explicit`.
(struct struct-decl (id name size align fields layout-kind loc)
  #:transparent)

(struct function-decl
  (id source-name binding-id link-label params ret body-stx loc)
  #:transparent)

(struct global-decl
  (id source-name binding-id link-label type init-stx init-kind loc)
  #:transparent)

(struct declared-module
  (path init-label bindings types structs functions globals
   exports imports dependencies loc)
  #:transparent)

(struct declared-program (entry-module entry-function modules)
  #:transparent)

;; ---------------------------------------------------------------------------
;; layout computation / validation

;; field-types is a vector of rt types.  Returns (values size align offsets)
;; where offsets is a vector of byte offsets in the same order.
(define (compute-natural-layout field-types layout-lookup)
  (unless (vector? field-types)
    (raise-argument-error 'compute-natural-layout "vector?" field-types))
  (define n (vector-length field-types))
  (define offsets (make-vector n 0))
  (define cursor 0)
  (define max-align 1)
  (for ([i (in-range n)])
    (define t (vector-ref field-types i))
    (define-values (size align) (type-size-align t layout-lookup))
    (set! max-align (max max-align align))
    (set! cursor (align-up cursor align))
    (vector-set! offsets i cursor)
    (set! cursor (+ cursor size)))
  (values (align-up cursor max-align) max-align offsets))

;; Validate an explicit layout.  Returns a list of diagnostic message strings
;; (empty means valid).
(define (validate-explicit-layout size align field-types offsets layout-lookup)
  (define errors '())
  (define (err! fmt . args)
    (set! errors (cons (apply format fmt args) errors)))
  (unless (and (exact-integer? size) (>= size 0))
    (err! "layout size must be a non-negative integer, got ~s" size))
  (unless (and (exact-integer? align)
               (>= align 1)
               (= (bitwise-and align (sub1 align)) 0))
    (err! "layout align must be a power of two >= 1, got ~s" align))
  (unless (and (vector? field-types) (vector? offsets)
               (= (vector-length field-types) (vector-length offsets)))
    (rt-error 'rt-declare
              "field-types and offsets must be equal-length vectors"
              (origin 'rt-declare 'layout #f)))
  (when (and (exact-integer? size) (exact-integer? align) (>= align 1))
    (define n (vector-length field-types))
    (define intervals '())
    (define max-end 0)
    (define max-align 1)
    (for ([i (in-range n)])
      (define t (vector-ref field-types i))
      (define off (vector-ref offsets i))
      (define-values (fsize falign) (type-size-align t layout-lookup))
      (set! max-align (max max-align falign))
      (cond
        [(not (and (exact-integer? off) (>= off 0)))
         (err! "field ~a offset must be a non-negative integer, got ~s" i off)]
        [else
         (unless (= (modulo off falign) 0)
           (err! "field ~a offset ~a is not aligned to ~a (align ~a)"
                 i off falign falign))
         (define end (+ off fsize))
         (set! max-end (max max-end end))
         (when (> end size)
           (err! "field ~a range [~a, ~a) exceeds layout size ~a"
                 i off end size))
         (when (> fsize 0)
           (set! intervals (cons (list off end i) intervals)))]))
    (when (and (exact-integer? size) (< size max-end))
      (err! "layout size ~a is smaller than fields end ~a" size max-end))
    (when (and (exact-integer? align) (< align max-align))
      (err! "layout align ~a is smaller than field max align ~a" align max-align))
    ;; Non-overlap check on positive-size field intervals.
    (define sorted (sort intervals < #:key car))
    (let loop ([rest sorted])
      (when (and (pair? rest) (pair? (cdr rest)))
        (define a (car rest))
        (define b (cadr rest))
        (when (> (cadr a) (car b))
          (err! "fields ~a and ~a overlap: [~a, ~a) and [~a, ~a)"
                (caddr a) (caddr b) (car a) (cadr a) (car b) (cadr b)))
        (loop (cdr rest)))))
  (reverse errors))

(define (layout-pair-of-struct-decl d)
  (and (struct-decl? d) (cons (struct-decl-size d) (struct-decl-align d))))

(define (layout-lookup-from-structs structs)
  (lambda (type-id)
    (define d (hash-ref structs type-id #f))
    (layout-pair-of-struct-decl d)))

;; Convenience for declaration construction/tests.
(define (field-type-size/align t layout-lookup)
  (type-size-align t layout-lookup))
