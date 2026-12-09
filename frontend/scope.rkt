#lang racket/base

;; 01 §3: scope sets, binding tables, and maximum-subset resolution.
;;
;; scope-set is immutable and sorted by descending scope id.  A binding is
;; stored on the scope with the maximum id in the identifier's scope set.
;; Resolution therefore only has to visit the scopes carried by an
;; identifier, and shadowing falls out of the subset relation.

(provide
 (struct-out scope)
 (struct-out binding)
 scope-id
 scope-kind
 scope-table
 new-scope
 new-scope-id
 scope-set
 scope-set?
 empty-scope-set
 scope-set-scopes
 scope-set-key
 scope-set-add
 scope-set-remove
 scope-set-flip
 scope-set-member?
 scope-set-subset?
 scope-set=?
 scope-set-max
 scope-set-max-id
 scope-set-empty?
 add-binding!
 resolve
 free-identifier=?
 bound-identifier=?
 binding?
 binding-kind
 binding-payload
 binding-identity=?
 datum->syntax
)

(require racket/list
         "syntax.rkt")

;; Scope ids are monotonically increasing and never reused (S2).
(define scope-counter 0)
(define (new-scope-id)
  (begin0 scope-counter (set! scope-counter (add1 scope-counter))))

;; ---------------------------------------------------------------------------
;; scope identity and binding tables

(struct scope (id kind [table #:mutable])
  #:transparent
  #:property prop:custom-write
  (lambda (s port mode)
    (if (scope? s)
        (fprintf port "#<scope:~a:~a>" (scope-id s) (scope-kind s))
        (display s port))))

;; table : phase -> hash[symbol -> hash[scope-key -> binding]]
(define (new-scope kind)
  (scope (new-scope-id) kind (make-hash)))

;; ---------------------------------------------------------------------------
;; immutable scope sets

;; A scope-key is a descending list of ids.  Using ids (rather than scope
;; structs) as table keys avoids cyclic `equal?` on mutable tables.
(define (make-scope-set scopes)
  (let ([sorted (sort scopes > #:key scope-id)])
    (scope-set sorted (map scope-id sorted))))

(struct scope-set (scopes key)
  #:transparent
  #:property prop:custom-write
  (lambda (s port mode)
    (if (scope-set? s)
        (fprintf port "#<scope-set:~a>" (scope-set-key s))
        (display s port))))

(define empty-scope-set (scope-set '() '()))

;; ---------------------------------------------------------------------------
;; datum->syntax (Racket-compatible, 01 §2)
;;
;; Nested syntax objects are preserved as-is; only non-syntax nodes are wrapped
;; with the context's scopes, srcloc, and properties.  A `#f` context means an
;; empty scope set, `#f` srcloc, and empty properties, so macro code can create
;; identifiers that resolve in the initial environment (like the host prelude).

(define (datum->syntax ctx d)
  (define sc (if (stx? ctx) (stx-scopes ctx) empty-scope-set))
  (define loc (and (stx? ctx) (stx-srcloc ctx)))
  (define props (if (stx? ctx) (stx-props ctx) '()))
  (let rebuild ([d d])
    (cond
      [(stx? d) d]
      [(pair? d)
       (stx (cons (rebuild (car d)) (rebuild (cdr d))) sc loc props)]
      [(vector? d)
       (stx (for/vector ([x (in-vector d)]) (rebuild x)) sc loc props)]
      [else (stx d sc loc props)])))

(define (scope-set-empty? s) (null? (scope-set-key s)))

(define (scope-set-member? s sc)
  (and (scope? sc)
       (let ([id (scope-id sc)])
         (and (memv id (scope-set-key s)) #t))))

(define (scope-set-add s sc)
  (cond
    [(scope-set-member? s sc) s]
    [else (make-scope-set (cons sc (scope-set-scopes s)))]))

(define (scope-set-remove s sc)
  (if (not (scope-set-member? s sc))
      s
      (make-scope-set
       (filter (lambda (x) (not (= (scope-id x) (scope-id sc))))
               (scope-set-scopes s)))))

(define (scope-set-flip s sc)
  (if (scope-set-member? s sc)
      (scope-set-remove s sc)
      (scope-set-add s sc)))

;; Both keys are descending lists of ids.
(define (scope-set-subset? a b)
  (let ([ka (scope-set-key a)] [kb (scope-set-key b)])
    (let loop ([a ka] [b kb])
      (cond
        [(null? a) #t]
        [(null? b) #f]
        [(= (car a) (car b)) (loop (cdr a) (cdr b))]
        [(< (car a) (car b)) (loop a (cdr b))]
        [else #f]))))

(define (scope-set=? a b)
  (equal? (scope-set-key a) (scope-set-key b)))

(define (scope-set-max s)
  (and (pair? (scope-set-scopes s)) (car (scope-set-scopes s))))

(define (scope-set-max-id s)
  (and (pair? (scope-set-key s)) (car (scope-set-key s))))

;; ---------------------------------------------------------------------------
;; bindings and resolution

(struct binding (kind payload)
  #:transparent
  #:property prop:custom-write
  (lambda (b port mode)
    (if (binding? b)
        (fprintf port "#<binding:~a>" (binding-kind b))
        (display b port))))

;; Binding identity for free-identifier=?.
(define (binding-identity=? a b)
  (define (identity= a b)
    (cond
      [(and (procedure? a) (procedure? b)) (eq? a b)]
      [(and (pair? a) (pair? b)) (equal? a b)]
      [else (equal? a b)]))
  (and (binding? a) (binding? b)
       (eq? (binding-kind a) (binding-kind b))
       (let ([a* (binding-payload a)] [b* (binding-payload b)])
         (identity= a* b*))))

;; add-binding! : scope-set × symbol × binding × phase -> binding
;;
;; Definitions are letrec-like (S5): the caller adds the binding before
;; expanding the RHS.  Duplicate {phase, sym, scope-set} is an error.
(define (add-binding! scopes sym b [phase 0])
  (unless (scope-set? scopes) (raise-argument-error 'add-binding! "scope-set?" scopes))
  (unless (symbol? sym) (raise-argument-error 'add-binding! "symbol?" sym))
  (unless (binding? b) (raise-argument-error 'add-binding! "binding?" b))
  (define max-sc (scope-set-max scopes))
  (unless max-sc
    (error 'add-binding! "cannot add a binding to an empty scope set: ~a" sym))
  (define tbl (scope-table max-sc))
  (define phase-tbl (hash-ref! tbl phase (lambda () (make-hash))))
  (define sym-tbl (hash-ref! phase-tbl sym (lambda () (make-hash))))
  (define key (scope-set-key scopes))
  (when (hash-has-key? sym-tbl key)
    (error 'add-binding!
           "duplicate definition of ~a at phase ~a with scope set ~a"
           sym phase key))
  (hash-set! sym-tbl key b)
  b)

;; resolve : syntax × phase × initial-lookup -> binding | #f | 'ambiguous
;;
;; `initial-lookup` is a procedure (phase symbol -> binding | #f), or #f.
(define (resolve id phase initial-lookup)
  (unless (identifier? id)
    (raise-argument-error 'resolve "identifier?" id))
  (define id-set (stx-scopes id))
  (define id-key (scope-set-key id-set))
  (define sym (stx-e id))
  (define candidates
    (let loop ([scs (scope-set-scopes id-set)] [acc '()])
      (cond
        [(null? scs) (reverse acc)]
        [else
         (define sc (car scs))
         (define phase-tbl (hash-ref (scope-table sc) phase #f))
         (define sym-tbl (and phase-tbl (hash-ref phase-tbl sym #f)))
         (define more
           (if sym-tbl
               (filter (lambda (kv) (id-list-subset? (car kv) id-key))
                       (hash->list sym-tbl))
               '()))
         (loop (cdr scs) (append more acc))])))
  (if (null? candidates)
      (and initial-lookup (initial-lookup phase sym))
      (let* ([maximal
              (filter (lambda (cand)
                        (not (ormap (lambda (other)
                                      (and (not (eq? cand other))
                                           (id-list-proper-subset? (car cand) (car other))))
                                    candidates)))
                      candidates)]
             [first (car maximal)])
        (cond
          [(null? (cdr maximal)) (cdr first)]
          [(andmap (lambda (c) (equal? (car c) (car first))) (cdr maximal))
           (cdr first)]
          [else 'ambiguous]))))

(define (id-list-subset? a b)
  (let loop ([a a] [b b])
    (cond
      [(null? a) #t]
      [(null? b) #f]
      [(= (car a) (car b)) (loop (cdr a) (cdr b))]
      [(< (car a) (car b)) (loop a (cdr b))]
      [else #f])))

(define (id-list-proper-subset? a b)
  (and (id-list-subset? a b) (not (equal? a b))))

;; free-identifier=? : syntax × syntax × phase × initial-lookup -> boolean
(define (free-identifier=? a b phase [initial-lookup #f])
  (unless (identifier? a) (raise-argument-error 'free-identifier=? "identifier?" a))
  (unless (identifier? b) (raise-argument-error 'free-identifier=? "identifier?" b))
  (define ba (resolve a phase initial-lookup))
  (define bb (resolve b phase initial-lookup))
  (cond
    [(or (eq? ba 'ambiguous) (eq? bb 'ambiguous))
     (error 'free-identifier=? "ambiguous identifier at phase ~a" phase)]
    [(and ba bb) (binding-identity=? ba bb)]
    [(and (not ba) (not bb)) (eq? (stx-e a) (stx-e b))]
    [else #f]))

(define (bound-identifier=? a b)
  (unless (identifier? a) (raise-argument-error 'bound-identifier=? "identifier?" a))
  (unless (identifier? b) (raise-argument-error 'bound-identifier=? "identifier?" b))
  (and (eq? (stx-e a) (stx-e b))
       (scope-set=? (stx-scopes a) (stx-scopes b))))
