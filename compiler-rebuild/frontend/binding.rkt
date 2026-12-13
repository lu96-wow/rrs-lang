#lang racket/base

;; Explicit binding data and the identity-assignment pass.
;;
;; `def-req` is what a producer writes (the expander, a language consumer);
;; `assign-identities` is a pure fold that allocates hmnames and returns
;; `binding-event`s plus the threaded defined-table.  `lookup-binding` is the
;; maximal-subset resolver over a list of events (no hidden scope table).

(provide (struct-out def-req)
         (struct-out binding-event)
         (struct-out declaration)
         (struct-out initial-binding)
         empty-initial-env
         initial-env-add
         initial-env-ref
         hname->datum
         def-req->datum
         binding-event->datum
         defined-table->datum
         assign-identities
         lookup-binding)

(require racket/list
         "../common/api.rkt")

(struct def-req (phase space name-id form-index origin) #:transparent)
;; phase      : exact-nonnegative-integer      ; the *binding* phase
;; space      : 'value | 'type | 'macro
;; name-id    : syntax (identifier)
;; form-index : exact-nonnegative-integer      ; position in the module body

;; The language consumer's enrichment of a binding.  Keyed by hname.
(struct declaration (kind type) #:transparent)

;; ---------------------------------------------------------------------------
;; events

;; ONE binding shape for definitions and imports.  `origin`/`source-path`
;; discriminates:
;;   local definition -> source-path = #f, origin = source | macro | prelude
;;   import           -> source-path = provider path, origin = imported
;;
;; `scope-ids` is the scope set the binding was installed under.  Resolution is
;; the same maximal-subset rule the expander uses, but over this list instead
;; of a hidden table.
(struct binding-event
  (phase space hname name scope-ids form-index origin source-path)
  #:transparent)
;; hname : hname (common/scope.rkt)

;; ---------------------------------------------------------------------------
;; initial env (explicit data, not hidden in an expansion context)

;; One initial binding.  `origin` is core-form | primitive | prelude; `payload`
;; is the core-form tag when origin = core-form.
(struct initial-binding (origin payload) #:transparent)

;; immutable hash[(list phase space name) -> initial-binding]
(define empty-initial-env (hash))

(define (initial-env-add env phase space name origin [payload #f])
  (hash-set env (list phase space name) (initial-binding origin payload)))

(define (initial-env-ref env phase space name)
  (hash-ref env (list phase space name) #f))

;; ---------------------------------------------------------------------------
;; datum views

(define (hname->datum hn)
  (define id (hname-id hn))
  (cond
    [(module-id? id)
     (list 'module-ref (module-id-path id) (module-id-phase id) (module-id-defined-sym id))]
    [(key? id) (list 'local-ref (key-name id) (key-id id))]
    [else id]))

(define (def-req->datum r)
  (list 'def-req
        (def-req-phase r)
        (def-req-space r)
        (stx->datum (def-req-name-id r))
        (scope-set-ids (stx-scopes (def-req-name-id r)))
        (def-req-form-index r)
        (def-req-origin r)))

(define (binding-event->datum e)
  (list 'binding
        (binding-event-phase e)
        (binding-event-space e)
        (hname->datum (binding-event-hname e))
        (binding-event-name e)
        (binding-event-scope-ids e)
        (binding-event-form-index e)
        (binding-event-origin e)
        (binding-event-source-path e)))

;; ---------------------------------------------------------------------------
;; identity assignment (one pure pass)

;; Descending scope-id lists, sorted by make-scope-set; same rule as the
;; expander, but over plain lists so no table is involved.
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

;; Racket-style defined-symbol selection, but as a pure fold over explicit data.
;;
;; defined-table : immutable hash[defined-sym -> (source-symbol . scope-ids)]
;;
;; It is fully printable and can be threaded across producers: the expander
;; allocates the names it sees, then a language consumer continues with the
;; returned table.  Plain names (scope-ids = the module base) keep their
;; spelling; macro-introduced names get x.1, x.2, ...
(define (allocate-defined-sym sym ids base-ids table)
  (define plain? (equal? ids base-ids))
  (if plain?
      (values sym (hash-set table sym (cons sym ids)))
      (let loop ([n 1])
        (define candidate (string->symbol (format "~a.~a" sym n)))
        (define old (hash-ref table candidate #f))
        (if (and old (not (equal? old (cons sym ids))))
            (loop (add1 n))
            (values candidate (hash-set table candidate (cons sym ids)))))))

(define (defined-table->datum table)
  (for/list ([pr (in-list (sort (hash->list table) symbol<? #:key car))])
    (list (car pr) (car (cdr pr)) (cdr (cdr pr)))))

;; assign-identities : (listof def-req) x path x base-scope-ids [defined-table]
;;   -> (values (listof binding-event) defined-table)
(define (assign-identities reqs path base-ids [defined-table (hash)])
  (define-values (table events)
    (for/fold ([table defined-table] [events '()]) ([r (in-list reqs)])
      (define name-id (def-req-name-id r))
      (define name (stx-e name-id))
      (define ids (scope-set-ids (stx-scopes name-id)))
      (define-values (defined-sym table*)
        (allocate-defined-sym name ids base-ids table))
      (define hn (make-module-hname (def-req-space r) path (def-req-phase r)
                                    defined-sym name))
      (define ev (binding-event (def-req-phase r) (def-req-space r) hn
                                name ids
                                (def-req-form-index r)
                                (def-req-origin r)
                                #f))
      (values table* (append events (list ev)))))
  (values events table))

;; ---------------------------------------------------------------------------
;; resolution over an explicit binding list

(define (lookup-binding id bindings phase space)
  (define id-scopes (scope-set-ids (stx-scopes id)))
  (define name (stx-e id))
  (define candidates
    (for/list ([e (in-list bindings)]
               #:when (and (eq? (binding-event-name e) name)
                           (eq? (binding-event-phase e) phase)
                           (or (not space) (eq? (binding-event-space e) space))
                           (ids-subset? (binding-event-scope-ids e) id-scopes)))
      e))
  (define maximal
    (filter (lambda (c)
              (not (for/or ([o (in-list candidates)])
                     (and (not (eq? c o))
                          (ids-proper-subset? (binding-event-scope-ids c)
                                              (binding-event-scope-ids o))))))
            candidates))
  (cond
    [(null? maximal) (values #f 'unbound)]
    [(null? (cdr maximal)) (values (car maximal) 'ok)]
    [(for/and ([m (in-list maximal)])
       (hname=? (binding-event-hname m) (binding-event-hname (car maximal))))
     (values (car maximal) 'ok)]
    [else (values #f 'ambiguous)]))
