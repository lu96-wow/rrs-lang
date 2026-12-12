#lang racket/base

;; rt front-end hygienic names.
;;
;; This file is the single place that knows how rt maps syntax identifiers to
;; hnames.  Other rt passes should use these helpers instead of inventing
;; their own make-hname/scope-set logic.

(provide value-hname
         type-hname
         field-hname
         asm-vreg-hname
         resolve-hname
         resolve-value-hname
         resolve-type-hname
         resolve-field-hname
         resolve-field-hname-id
         asm-vreg-key)

(require racket/list
         "../../common/api.rkt"
         "../../types/api.rkt")

(define (value-hname key spelling)
  (make-hname 'value key spelling))

(define (type-hname labels spelling)
  (make-hname 'type labels spelling))

;; Field identity carries its declaration scope key so a field reference can
;; be matched by maximum scope-subset within the type's field list.
(define (field-hname id)
  (make-hname 'field
              (list 'field (stx-e id) (scope-set-key (stx-scopes id)))
              (stx-e id)))

(define (asm-vreg-hname id)
  (make-hname 'vreg (make-key (stx-e id)) (stx-e id)))

(define (asm-vreg-key id)
  (cons (stx-e id) (scope-set-key (stx-scopes id))))

(define (resolve-hname id phase space)
  (define b (resolve id phase space (lambda (_p _s _n) #f)))
  (cond
    [(eq? b 'ambiguous) 'ambiguous]
    [(binding? b) (binding-hname b)]
    [else #f]))

(define (resolve-value-hname id)
  (resolve-hname id 0 'value))

(define (resolve-type-hname id)
  (resolve-hname id 0 'type))

(define (field-entry-id f) (hname-id (car f)))

(define (field-entry-subset? f id)
  (define hid (field-entry-id f))
  (and (pair? hid)
       (eq? (cadr hid) (stx-e id))
       (scope-key-subset? (caddr hid) (scope-set-key (stx-scopes id)))))

;; Same as field-entry-subset?, but the reference is already a field hname
;; captured by parse (used by the typed (field-ref place field) form, where the
;; struct type is not known until typecheck).
(define (field-entry-hname-subset? f ref)
  (define hid (field-entry-id f))
  (define rid (hname-id ref))
  (and (pair? hid)
       (pair? rid)
       (eq? (cadr hid) (cadr rid))
       (scope-key-subset? (caddr hid) (caddr rid))))

(define (resolve-field-hname* bt subset? display)
  (define fields (or (struct-fields bt) '()))
  (define candidates
    (filter (lambda (f) (subset? f)) fields))
  (cond
    [(null? candidates)
     (error 'rt-names "no field ~a in ~a" display (type->string bt))]
    [else
     (define maximal
       (filter
        (lambda (f)
          (define kf (caddr (field-entry-id f)))
          (not (ormap (lambda (g)
                        (define kg (caddr (field-entry-id g)))
                        (and (not (equal? kf kg))
                             (scope-key-subset? kf kg)))
                      candidates)))
        candidates))
     (cond
       [(null? (cdr maximal)) (car (car maximal))]
       [(andmap (lambda (f) (equal? (field-entry-id f)
                                    (field-entry-id (car (car maximal)))))
                maximal)
        (car (car maximal))]
       [else (error 'rt-names "ambiguous field ~a in ~a"
                    display (type->string bt))])]))

(define (resolve-field-hname bt id)
  (resolve-field-hname* bt
                        (lambda (f) (field-entry-subset? f id))
                        (stx-e id)))

(define (resolve-field-hname-id bt ref)
  (resolve-field-hname* bt
                        (lambda (f) (field-entry-hname-subset? f ref))
                        (hname-display ref)))
