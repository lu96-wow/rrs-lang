#lang racket/base

;; Scope worlds, bindings, hygienic names, and identifier resolution.

(provide
 scope-world? make-scope-world
 new-scope new-interned-scope
 scope-with-id
 alloc-symbol-id!

 key? key key-name key-id make-key
 module-id? module-id module-id-path module-id-phase module-id-defined-sym
 make-module-id
 hname? hname hname-space hname-id hname-spelling
 hname=? hname->datum hname-display
 make-module-hname
 binding? binding raw-binding make-binding
 binding-kind binding-payload binding-hname
 binding-identity=?
 choose-defined-sym allocate-defined-sym

 add-binding! resolve
 identifier-hname resolve-value-hname
 free-identifier=? bound-identifier=?)

(require racket/list
         "printable.rkt"
         "syntax.rkt"
         "scope-set.rkt"
         "phase.rkt"
         "path.rkt")

;; ---------------------------------------------------------------------------
;; session state

(struct scope-world (tables next-scope-id next-key-id next-symbol-id
                     resolve-cache)
  #:mutable)

(define (make-scope-world)
  (scope-world (make-hash) 0 0 0 (make-hash)))

(define (next-scope-id! world)
  (define id (scope-world-next-scope-id world))
  (set-scope-world-next-scope-id! world (add1 id))
  id)

(define (next-key-id! world)
  (define id (scope-world-next-key-id world))
  (set-scope-world-next-key-id! world (add1 id))
  id)

(define (alloc-symbol-id! world)
  (define id (scope-world-next-symbol-id world))
  (set-scope-world-next-symbol-id! world (add1 id))
  id)

;; ---------------------------------------------------------------------------
;; scopes

(define (scope-table world sc)
  (hash-ref! (scope-world-tables world) (scope-id sc)
             (lambda () (make-hash))))

(define (scope-with-id world kind interned? id)
  (hash-set! (scope-world-tables world) id (make-hash))
  (scope id (make-scope-key id) kind interned?))

(define (new-scope world kind)
  (scope-with-id world kind #f (next-scope-id! world)))

(define (new-interned-scope world kind)
  (scope-with-id world kind #t (next-scope-id! world)))

;; ---------------------------------------------------------------------------
;; keys, module ids, hnames

(struct key (name id)
  #:property prop:printable
  (lambda (self)
    (list 'key (key-name self) (key-id self))))

(define (make-key world name)
  (key name (next-key-id! world)))

(struct module-id (path phase defined-sym)
  #:property prop:printable
  (lambda (self)
    (list 'module-id
          (let ([p (module-id-path self)])
            (if (module-path? p) (module-path->datum p) p))
          (module-id-phase self)
          (module-id-defined-sym self))))

(define (make-module-id path phase defined-sym)
  (define p (cond
              [(module-path? path) path]
              [(or (symbol? path) (list? path)) (datum->module-path path)]
              [else (raise-argument-error 'make-module-id "module path" path)]))
  (unless (phase-name? phase)
    (raise-argument-error 'make-module-id "known phase" phase))
  (unless (symbol? defined-sym)
    (raise-argument-error 'make-module-id "symbol?" defined-sym))
  (module-id p phase defined-sym))

(struct hname (space id spelling)
  #:property prop:printable
  (lambda (self)
    (list 'hname
          (hname-space self)
          (hname-id self)
          (hname-spelling self))))

(define (make-module-hname space path phase defined-sym spelling)
  (hname space (make-module-id path phase defined-sym) spelling))

(define (hname=? a b)
  (and (hname? a)
       (hname? b)
       (eq? (hname-space a) (hname-space b))
       (equal? (hname-id a) (hname-id b))))

(define (hname-display h [default "?"])
  (if (hname? h)
      (or (hname-spelling h) default)
      default))

(define (hname->datum h)
  (unless (hname? h)
    (raise-argument-error 'hname->datum "hname?" h))
  (define id (hname-id h))
  (cond
    [(module-id? id)
     (define p (module-id-path id))
     (list 'module-ref
           (if (module-path? p) (module-path->datum p) p)
           (module-id-phase id)
           (module-id-defined-sym id))]
    [(key? id) (list 'local-ref (key-name id) (key-id id))]
    [else id]))

;; ---------------------------------------------------------------------------
;; bindings

(struct binding (kind payload hname)
  #:property prop:printable
  (lambda (self)
    (list 'binding
          (binding-kind self)
          (binding-payload self)
          (binding-hname self))))

(define raw-binding binding)

(define (default-hname kind payload)
  (case kind
    [(core-form)
     (hname 'core payload (and (symbol? payload) payload))]
    [(primitive)
     (hname 'primitive payload (and (symbol? payload) payload))]
    [(variable)
     (if (key? payload)
         (hname 'value payload (key-name payload))
         (hname 'value payload #f))]
    [(transformer)
     (cond
       [(and (pair? payload) (hname? (car payload))) (car payload)]
       [else (hname 'macro 'anonymous-transformer 'transformer)])]
    [(type) (hname 'type payload #f)]
    [(label) (hname 'label payload #f)]
    [else (hname 'value payload #f)]))

(define (make-binding kind payload [hname* #f])
  (binding kind payload (or hname* (default-hname kind payload))))

(define (binding-identity=? a b)
  (and (binding? a)
       (binding? b)
       (hname=? (binding-hname a) (binding-hname b))))

;; ---------------------------------------------------------------------------
;; binding tables

(define (lookup-binding-table world sc phase space)
  (define tbl (hash-ref (scope-world-tables world) (scope-id sc) #f))
  (and tbl
       (let ([phase-tbl (hash-ref tbl phase #f)])
         (and phase-tbl (hash-ref phase-tbl space #f)))))

(define (ensure-binding-table world sc phase space)
  (define tbl (scope-table world sc))
  (define phase-tbl (hash-ref! tbl phase (lambda () (make-hash))))
  (hash-ref! phase-tbl space (lambda () (make-hash))))

(define (add-binding! world scopes space sym b
                      [phase phase-runtime] [replace? #f])
  (unless (scope-set? scopes)
    (raise-argument-error 'add-binding! "scope-set?" scopes))
  (unless (memq space '(value type macro label))
    (raise-argument-error 'add-binding! "(or/c 'value 'type 'macro 'label)" space))
  (unless (symbol? sym)
    (raise-argument-error 'add-binding! "symbol?" sym))
  (unless (binding? b)
    (raise-argument-error 'add-binding! "binding?" b))
  (define max-sc (scope-set-max scopes))
  (unless max-sc
    (error 'add-binding! "cannot bind in an empty scope set: ~a" sym))
  (define space-tbl (ensure-binding-table world max-sc phase space))
  (define sym-tbl (hash-ref! space-tbl sym (lambda () (make-hash))))
  (define ids (scope-set-key scopes))
  (cond
    [(hash-has-key? sym-tbl ids)
     (if replace?
         (hash-set! sym-tbl ids b)
         (error 'add-binding!
                "duplicate definition of ~a at phase ~a space ~a with scope set ~a"
                sym phase space
                (reverse (for/list ([id (in-vector ids)]) id))))]
    [else (hash-set! sym-tbl ids b)])
  ;; Binding tables are mutable; any update invalidates cached resolutions.
  (hash-clear! (scope-world-resolve-cache world))
  b)

(define (resolve-world-binding world id phase space)
  (define id-scopes (stx-scopes id))
  (define id-ids (scope-set-ids id-scopes))
  (define sym (stx-e id))
  (define cache (scope-world-resolve-cache world))
  (define cache-key (list phase space sym id-ids))
  (define missing (gensym 'resolve-missing))
  (define cached (hash-ref cache cache-key missing))
  (cond
    [(not (eq? cached missing)) cached]
    [else
     (define candidates
       (append*
        (for/list ([sc (in-vector (scope-set-scopes id-scopes))])
          (define space-tbl (lookup-binding-table world sc phase space))
          (define sym-tbl (and space-tbl (hash-ref space-tbl sym #f)))
          (if sym-tbl
              (for/list ([pr (in-list (hash->list sym-tbl))]
                         #:when (ids-subset? (car pr) id-ids))
                pr)
              '()))))
     (define result
       (cond
         [(null? candidates) #f]
         [else
          (define maximal
            (filter
             (lambda (cand)
               (not (for/or ([other (in-list candidates)])
                      (and (not (eq? cand other))
                           (ids-proper-subset? (car cand) (car other))))))
             candidates))
          (define first (car maximal))
          (cond
            [(null? (cdr maximal)) (cdr first)]
            [(andmap (lambda (c) (equal? (car c) (car first))) (cdr maximal))
             (cdr first)]
            [else 'ambiguous])]))
     (hash-set! cache cache-key result)
     result]))

(define (resolve world id phase space initial-lookup)
  (unless (identifier? id)
    (raise-argument-error 'resolve "identifier?" id))
  (unless (memq space '(value type macro label))
    (raise-argument-error 'resolve "(or/c 'value 'type 'macro 'label)" space))
  (define cached (resolve-world-binding world id phase space))
  (cond
    [cached cached]
    [else
     (and initial-lookup
          (initial-lookup phase space (stx-e id)))]))

;; ---------------------------------------------------------------------------
;; identifier equality

(define (identifier-hname world id phase space initial-lookup)
  (define b (resolve world id phase space initial-lookup))
  (cond
    [(eq? b 'ambiguous) 'ambiguous]
    [(binding? b) (binding-hname b)]
    [else #f]))

(define (resolve-value-hname world id)
  (identifier-hname world id phase-runtime 'value
                    (lambda (_phase _space _sym) #f)))

(define (free-identifier=? world a b
                           [phase phase-runtime]
                           [space 'value]
                           [initial-lookup #f])
  (unless (identifier? a) (raise-argument-error 'free-identifier=? "identifier?" a))
  (unless (identifier? b) (raise-argument-error 'free-identifier=? "identifier?" b))
  (define (lookup id sp)
    (define r (resolve world id phase sp initial-lookup))
    (when (eq? r 'ambiguous)
      (error 'free-identifier=? "ambiguous identifier at phase ~a space ~a" phase sp))
    r)
  (cond
    [(eq? space 'all)
     (define spaces '(value type macro label))
     (define as (map (lambda (sp) (lookup a sp)) spaces))
     (define bs (map (lambda (sp) (lookup b sp)) spaces))
     (define any-a? (ormap binding? as))
     (define any-b? (ormap binding? bs))
     (cond
       [(and (not any-a?) (not any-b?)) (eq? (stx-e a) (stx-e b))]
       [(or (not any-a?) (not any-b?)) #f]
       [else
        (for/and ([ba (in-list as)] [bb (in-list bs)])
          (or (and (not (binding? ba)) (not (binding? bb)))
              (and (binding? ba) (binding? bb)
                   (binding-identity=? ba bb))))])]
    [(memq space '(value type macro label))
     (define ba (lookup a space))
     (define bb (lookup b space))
     (cond
       [(and (binding? ba) (binding? bb)) (binding-identity=? ba bb)]
       [(and (not ba) (not bb)) (eq? (stx-e a) (stx-e b))]
       [else #f])]
    [else
     (raise-argument-error
      'free-identifier=? "(or/c 'value 'type 'macro 'label 'all)" space)]))

(define (bound-identifier=? a b [phase phase-runtime])
  (and (identifier? a)
       (identifier? b)
       (eq? (stx-e a) (stx-e b))
       (scope-set=? (stx-scopes a) (stx-scopes b))))

;; ---------------------------------------------------------------------------
;; defined-symbol allocation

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

(define (choose-defined-sym id base-stx defined-table)
  (unless (identifier? id)
    (raise-argument-error 'choose-defined-sym "identifier?" id))
  (define sym (stx-e id))
  (define base-id (datum->syntax/context base-stx sym))
  (define plain? (bound-identifier=? id base-id phase-runtime))
  (define chosen
    (if plain?
        sym
        (let loop ([n 1])
          (define candidate (string->symbol (format "~a.~a" sym n)))
          (define old (hash-ref defined-table candidate #f))
          (if (and old (not (bound-identifier=? old id phase-runtime)))
              (loop (add1 n))
              candidate))))
  (hash-set! defined-table chosen id)
  chosen)
