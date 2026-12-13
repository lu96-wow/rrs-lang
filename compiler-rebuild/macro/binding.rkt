#lang racket/base

;; Macro-frontend identity allocation and lookup.
;;
;; This is the macro-only counterpart of the legacy spec/binding.rkt.  It allocates
;; identities for transformer and phase-1-value bindings only; it never creates
;; a language value/type/label binding.

(provide (struct-out macro-def-req)
         macro-def-req->datum
         assign-macro-identities
         lookup-macro-binding
         defined-table->datum)

(require racket/list
         "../common/api.rkt"
         "model.rkt")

;; kind : transformer | phase1-value
(struct macro-def-req (kind phase name-id form-index origin) #:transparent)

(define (macro-def-req->datum r)
  (list 'macro-def-req
        (macro-def-req-kind r)
        (macro-def-req-phase r)
        (stx->datum (macro-def-req-name-id r))
        (macro-def-req-form-index r)
        (macro-def-req-origin r)))

;; The internal hname space for macro-language bindings:
;;   transformer    -> macro space, runtime phase
;;   phase1-value   -> value space, syntax phase (the macro language's value space)
(define (macro-kind->space kind)
  (case kind
    [(transformer) 'macro]
    [(phase1-value) 'value]
    [else (error 'macro-binding "unknown macro binding kind: ~a" kind)]))

(define (ids-subset? a b)
  (let loop ([a a] [b b])
    (cond
      [(null? a) #t]
      [(null? b) #f]
      [(= (car a) (car b)) (loop (cdr a) (cdr b))]
      [(< (car a) (car b)) (loop a (cdr b))]
      [else #f])))

(define (ids-proper-subset? a b)
  (and (ids-subset? a b) (not (equal? a b))))

;; assign-macro-identities :
;;   (listof macro-def-req) x path x base-scope-ids [defined-table]
;;   -> (values (listof macro-binding) defined-table)
(define (assign-macro-identities reqs path base-ids [defined-table (hash)])
  (define-values (table events)
    (for/fold ([table defined-table] [events '()]) ([r (in-list reqs)])
      (define name-id (macro-def-req-name-id r))
      (define name (stx-e name-id))
      (define ids (scope-set-ids (stx-scopes name-id)))
      (define-values (defined-sym table*)
        (allocate-defined-sym name ids base-ids table))
      (define kind (macro-def-req-kind r))
      (define space (macro-kind->space kind))
      (define phase (macro-def-req-phase r))
      (define hn (make-module-hname space path phase defined-sym name))
      (define ev (macro-binding kind phase hn name ids
                                (macro-def-req-form-index r)
                                (macro-def-req-origin r)
                                #f))
      (values table* (append events (list ev)))))
  (values events table))

;; lookup-macro-binding :
;;   identifier x (listof macro-binding) x phase [kind]
;;   -> (values macro-binding | #f, 'ok | 'unbound | 'ambiguous)
(define (lookup-macro-binding id bindings phase [kind #f])
  (define id-scopes (scope-set-ids (stx-scopes id)))
  (define name (stx-e id))
  (define candidates
    (for/list ([b (in-list bindings)]
               #:when (and (eq? (macro-binding-name b) name)
                           (phase=? (macro-binding-phase b) phase)
                           (or (not kind) (eq? (macro-binding-kind b) kind))
                           (ids-subset? (macro-binding-scope-ids b) id-scopes)))
      b))
  (define maximal
    (filter (lambda (c)
              (not (for/or ([o (in-list candidates)])
                     (and (not (eq? c o))
                          (ids-proper-subset? (macro-binding-scope-ids c)
                                              (macro-binding-scope-ids o))))))
            candidates))
  (cond
    [(null? maximal) (values #f 'unbound)]
    [(null? (cdr maximal)) (values (car maximal) 'ok)]
    [(for/and ([m (in-list maximal)])
       (hname=? (macro-binding-hname m)
                (macro-binding-hname (car maximal))))
     (values (car maximal) 'ok)]
    [else (values #f 'ambiguous)]))

(define (defined-table->datum table)
  (for/list ([pr (in-list (sort (hash->list table) symbol<? #:key car))])
    (list (car pr) (car (cdr pr)) (cdr (cdr pr)))))
