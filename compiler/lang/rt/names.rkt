#lang racket/base

;; rt names, syntax scopes, source conversion, and pure-data binding payloads.
;;
;; The macro frontend installs only macro/phase bindings.  rt installs
;; value/type bindings into the same common scope tables.  A binding payload is
;; printable data:
;;
;;   (rt-binding value     key type)
;;   (rt-binding procedure key #f)
;;   (rt-binding type      key type)
;;   (rt-binding type-ref  key #f)
;;
;; `key` is the printable hname datum for module names and `(local-ref ...)`
;; for local binders.  Source locations in AST data are
;; `#f` or `(src source start end)`.

(provide
 add-scope-to-syntax
 make-rt-syntax-list
 syntax-src
 syntax-head
 syntax-list
 syntax-is?
 syntax-nonempty-list?
 identifier-name
 datum-key

 make-rt-binding
 rt-binding? rt-binding-kind rt-binding-key rt-binding-type
 rt-value-binding? rt-procedure-binding? rt-type-binding? rt-type-ref-binding?
 binding-value

 module-hname-datum
 local-key-datum
 hname-datum-of-binding
 make-field-key
 field-key-name field-key-ids
 resolve-field-key

 strip-replace)

(require racket/list
         racket/match
         "../../common/api.rkt")

;; ---------------------------------------------------------------------------
;; syntax helpers

(define (add-scope-to-syntax s sc)
  (define (walk x)
    (define e (stx-e x))
    (define e*
      (cond
        [(pair? e) (cons (walk (car e)) (walk (cdr e)))]
        [(vector? e) (for/vector ([y (in-vector e)]) (walk y))]
        [else e]))
    (stx e* (scope-set-add (stx-scopes x) sc) (stx-srcloc x) (stx-props x)))
  (walk s))


(define (make-rt-syntax-list elems loc scopes [props (hash)])
  (for/fold ([out (make-syntax-nil scopes loc props)])
            ([x (in-list (reverse elems))])
    (stx (cons x out) scopes loc props)))

(define (syntax-src s [fallback #f])
  (define loc (and (stx? s) (stx-srcloc s)))
  (cond
    [(srcloc? loc)
     (list 'src (srcloc-source loc) (srcloc-start loc) (srcloc-end loc))]
    [else fallback]))

(define (syntax-head s)
  (define els (and (stx? s) (syntax-list-elements s)))
  (and els (identifier? (car els)) (stx-e (car els))))

(define (syntax-list s)
  (and (stx? s) (syntax-list-elements s)))

(define (syntax-is? s name)
  (eq? (syntax-head s) name))

(define (syntax-nonempty-list? s)
  (define es (syntax-list s))
  (and (pair? es) es))

(define (identifier-name s)
  (and (identifier? s) (stx-e s)))

(define (datum-key d)
  (if (symbol? d) d d))

;; ---------------------------------------------------------------------------
;; binding payloads

(define (make-rt-binding kind key type)
  (list 'rt-binding kind key type))
(define (rt-binding? x)
  (and (pair? x) (eq? (car x) 'rt-binding) (= 4 (length x))))
(define (rt-binding-kind x) (list-ref x 1))
(define (rt-binding-key x) (list-ref x 2))
(define (rt-binding-type x) (list-ref x 3))
(define (rt-value-binding? x) (and (rt-binding? x) (eq? (rt-binding-kind x) 'value)))
(define (rt-procedure-binding? x) (and (rt-binding? x) (eq? (rt-binding-kind x) 'procedure)))
(define (rt-type-binding? x) (and (rt-binding? x) (eq? (rt-binding-kind x) 'type)))
(define (rt-type-ref-binding? x) (and (rt-binding? x) (eq? (rt-binding-kind x) 'type-ref)))

(define (binding-value b) (and (binding? b) (binding-payload b)))

;; ---------------------------------------------------------------------------
;; hname / local key datum

(define (module-hname-datum space path defined-sym)
  (list 'module-ref path phase-runtime defined-sym))

(define (local-key-datum key)
  (list 'local-ref (key-name key) (key-id key)))

(define (hname-datum-of-binding b)
  (and (binding? b)
       (let ([h (binding-hname b)])
         (and (hname? h) (hname->datum h)))))

;; ---------------------------------------------------------------------------
;; field keys
;;
;; A field identity carries the declaration scope ids for hygienic resolution
;; within a struct type.  The printable form is `(field name (id ...))`.

(define (make-field-key id)
  (list 'field (stx-e id) (scope-set-ids (stx-scopes id))))

(define (field-key-name k)
  (and (pair? k) (eq? (car k) 'field) (cadr k)))

(define (field-key-ids k)
  (and (pair? k) (eq? (car k) 'field) (caddr k)))

(define (ids-subset? a b)
  (let loop ([a a] [b b])
    (cond
      [(null? a) #t]
      [(null? b) #f]
      [(= (car a) (car b)) (loop (cdr a) (cdr b))]
      [(< (car a) (car b)) (loop a (cdr b))]
      [else #f])))

(define (resolve-field-key struct-decl field-id-or-key)
  ;; struct-decl: (struct-decl key size align fields)
  (define fields (or (and struct-decl (list-ref struct-decl 4)) '()))
  (define name (if (identifier? field-id-or-key)
                   (stx-e field-id-or-key)
                   (field-key-name field-id-or-key)))
  (define ids (if (identifier? field-id-or-key)
                  (scope-set-ids (stx-scopes field-id-or-key))
                  (field-key-ids field-id-or-key)))
  (define (pick-maximal candidates)
    (filter (lambda (f)
              (define kf (field-key-ids (car f)))
              (not (ormap (lambda (g)
                            (define kg (field-key-ids (car g)))
                            (and (not (equal? kf kg))
                                 (ids-subset? kf kg)))
                          candidates)))
            candidates))
  (define scoped
    (filter (lambda (f)
              (define fk (car f))
              (and (field-key-name fk)
                   (eq? (field-key-name fk) name)
                   (ids-subset? (field-key-ids fk) ids)))
            fields))
  (cond
    [(pair? scoped)
     ;; Choose maximal scope id list, like scope resolution.
     (define maximal (pick-maximal scoped))
     (and (pair? maximal) (caar maximal))]
    [else
     ;; Cross-module field access: a provider struct's field key carries the
     ;; provider module's scopes, which are not a subset of the importer's
     ;; identifier scopes.  Field names are unique within a struct, so an
     ;; unambiguous name match is the imported struct's field.
     (define by-name
       (filter (lambda (f)
                 (define fk (car f))
                 (and (field-key-name fk)
                      (eq? (field-key-name fk) name)))
               fields))
     (cond
       [(= 1 (length by-name)) (caar by-name)]
       [else #f])]))

(define (strip-replace form)
  (if (syntax-is? form 'replace)
      (let ([es (syntax-list form)])
        (and es (cadr es)))
      form))
