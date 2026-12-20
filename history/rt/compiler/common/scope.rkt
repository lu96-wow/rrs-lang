#lang racket/base

;; Scopes, scope sets, bindings, and hygienic names.
;;
;; The representation follows Racket's expander:
;;
;;   * a scope has a monotonically increasing id and a stable hash key;
;;   * a scope set is an immutable, id-descending list together with a count
;;     and a xor hash code;
;;   * bindings are attached to the newest scope in a scope set;
;;   * resolution selects the maximal binding scope-set that is a subset of
;;     the identifier's scope set, and reports ambiguity otherwise.
;;
;; Binding identity is separate from scope-set membership:
;;
;;   * local bindings are identified by a freshly allocated key;
;;   * module bindings are identified by a module-id (path + phase + defined
;;     symbol);
;;   * `hname` is the single identity type used by every later pass.
;;
;; `spelling` in an hname is only for display, export names, and diagnostics.
;;
;; All mutable expander state lives in an explicit `scope-world`.  A compilation
;; creates one world and threads it through macro expansion and the rt frontend;
;; ids and binding tables are local to that world, so repeated/concurrent
;; compilations do not share counters or retain stale scope tables.

(provide
 ;; session state
 scope-world? make-scope-world alloc-symbol-id!
 ;; scope / scope-set
 scope? scope scope-id scope-key scope-kind scope-interned? scope-table
 new-scope
 new-interned-scope
 make-scope-key
 scope-set? scope-set scope-set-scopes scope-set-ids scope-set-count scope-set-code
 empty-scope-set
 scope-set-empty?
 scope-set-member?
 scope-set-add
 scope-set-remove
 scope-set-flip
 scope-set-subset?
 scope-set=?
 scope-set-max
 scope-set-max-id
 scope-set-key
 scope-set-key-subset?
 scope-key-subset?
 ;; bindings
 binding? binding raw-binding make-binding
 binding-kind binding-payload binding-hname
 binding-identity=?
 hname? hname hname-space hname-id hname-spelling
 hname=?
 hname-display
 hname->datum
 key? key key-name key-id
 make-key
 module-id? module-id module-id-path module-id-phase module-id-defined-sym
 make-module-id
 make-module-hname
 choose-defined-sym
 allocate-defined-sym
 ;; tables
 add-binding!
 resolve
 identifier-hname
 resolve-value-hname
 free-identifier=?
 bound-identifier=?
 datum->syntax)

(require racket/list
         "sexp.rkt"
         "syntax.rkt"
         "phase.rkt")

;; ---------------------------------------------------------------------------
;; scope world (explicit expander session state)

(struct scope-world (tables next-scope-id next-key-id next-symbol-id)
  #:mutable)

(define (make-scope-world)
  (scope-world (make-hash) 0 0 0))

(define (next-scope-id! world)
  (begin0 (scope-world-next-scope-id world)
          (set-scope-world-next-scope-id!
           world (add1 (scope-world-next-scope-id world)))))

(define (next-key-id! world)
  (begin0 (scope-world-next-key-id world)
          (set-scope-world-next-key-id!
           world (add1 (scope-world-next-key-id world)))))

;; Fresh symbol suffix for macro-generated temporaries.  Kept in the same
;; session world so names are deterministic for a given compilation.
(define (alloc-symbol-id! world)
  (begin0 (scope-world-next-symbol-id world)
          (set-scope-world-next-symbol-id!
           world (add1 (scope-world-next-symbol-id world)))))

;; ---------------------------------------------------------------------------
;; scope identity

;; A stable hash contribution for a scope id.  The exact function is not
;; semantic; it only lets scope-set equality reject most unequal sets quickly.
(define (make-scope-key id)
  (define x (bitwise-and id #x3fffffff))
  (bitwise-and
   (bitwise-xor (+ (* x #x9e3779b1) (arithmetic-shift id -11)) #x5bd1e995)
   #x3fffffff))

;; Scope objects are printable data; the mutable binding tables live in the
;; owning scope-world, keyed by the stable scope id.

(define (scope? x) (tagged-list? x 'scope))
(define (scope id key kind interned?) (list 'scope id key kind interned?))
(define (scope-id s) (list-ref s 1))
(define (scope-key s) (list-ref s 2))
(define (scope-kind s) (list-ref s 3))
(define (scope-interned? s) (list-ref s 4))
(define (scope-table world s)
  (hash-ref! (scope-world-tables world) (scope-id s) (lambda () (make-hash))))

;; table : phase -> space -> symbol -> hash[scope-ids -> binding]
(define (new-scope world kind)
  (define id (next-scope-id! world))
  (hash-set! (scope-world-tables world) id (make-hash))
  (scope id (make-scope-key id) kind #f))

(define (new-interned-scope world kind)
  (define id (next-scope-id! world))
  (hash-set! (scope-world-tables world) id (make-hash))
  (scope id (make-scope-key id) kind #t))

;; ---------------------------------------------------------------------------
;; immutable scope sets

(define (scope-set? x) (tagged-list? x 'scope-set))
(define (scope-set scopes ids count code)
  (list 'scope-set scopes ids count code))
(define (scope-set-scopes s) (list-ref s 1))
(define (scope-set-ids s) (list-ref s 2))
(define (scope-set-count s) (list-ref s 3))
(define (scope-set-code s) (list-ref s 4))

(define empty-scope-set (scope-set '() '() 0 0))

(define (make-scope-set scopes)
  (define sorted
    (sort (remove-duplicates scopes
                             #:key scope-id)
          > #:key scope-id))
  (if (null? sorted)
      empty-scope-set
      (scope-set sorted
                 (map scope-id sorted)
                 (length sorted)
                 (for/fold ([code 0]) ([sc (in-list sorted)])
                   (bitwise-xor code (scope-key sc))))))

(define (scope-set-empty? s) (zero? (scope-set-count s)))

(define (scope-set-member? s sc)
  (and (scope? sc)
       (let ([id (scope-id sc)])
         (and (memv id (scope-set-ids s)) #t))))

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

;; Both ids lists are descending.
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

(define (scope-set-subset? a b)
  (or (eq? a b)
      (ids-subset? (scope-set-ids a) (scope-set-ids b))))

(define (scope-set=? a b)
  (or (eq? a b)
      (and (= (scope-set-count a) (scope-set-count b))
           (= (scope-set-code a) (scope-set-code b))
           (equal? (scope-set-ids a) (scope-set-ids b)))))

;; Racket chooses the newest non-interned scope, or the newest scope if all
;; scopes are interned.
(define (scope-set-max s)
  (define scs (scope-set-scopes s))
  (and (pair? scs)
       (or (for/first ([sc (in-list scs)] #:unless (scope-interned? sc)) sc)
           (car scs))))

(define (scope-set-max-id s)
  (and (pair? (scope-set-ids s)) (car (scope-set-ids s))))

;; The hash key for a binding table entry.
(define (scope-set-key s) (scope-set-ids s))
(define (scope-set-key-subset? a b) (ids-subset? a b))
(define (scope-key-subset? a b) (ids-subset? a b))

;; ---------------------------------------------------------------------------
;; hygienic names

;; A fresh local binding key.  Two local binders always allocate different
;; keys, even when their source spelling is the same.
(define (key? x) (tagged-list? x 'key))
(define (key name id) (list 'key name id))
(define (key-name k) (list-ref k 1))
(define (key-id k) (list-ref k 2))

(define (make-key world name)
  (key name (next-key-id! world)))

;; A module-level binding identity.  `defined-sym` is the Racket-style
;; defined symbol: the source symbol when the identifier has no extra scopes,
;; otherwise a generated symbol such as `x.1`.  `phase` is normally a named
;; phase symbol; exact integers are accepted only for the legacy reference
;; pages.
(define (module-id? x) (tagged-list? x 'module-id))
(define (module-id path phase defined-sym) (list 'module-id path phase defined-sym))
(define (module-id-path x) (list-ref x 1))
(define (module-id-phase x) (list-ref x 2))
(define (module-id-defined-sym x) (list-ref x 3))

(define (make-module-id path phase defined-sym)
  (unless (or (symbol? path) (list? path))
    (raise-argument-error 'make-module-id "(or/c symbol? list?)" path))
  (unless (or (symbol? phase) (exact-integer? phase))
    (raise-argument-error 'make-module-id "(or/c symbol? exact-integer?)" phase))
  (unless (symbol? defined-sym)
    (raise-argument-error 'make-module-id "symbol?" defined-sym))
  (module-id path phase defined-sym))

(define (make-module-hname space path phase defined-sym spelling)
  (hname space (make-module-id path phase defined-sym) spelling))

;; Defined-symbol allocation has two entry points:
;;   - `allocate-defined-sym` works on descending scope-id lists and printable
;;     tables, without syntax objects;
;;   - `choose-defined-sym` works on identifiers and the expander's syntax
;;     table.
;; Both implement the same Racket-style rule and are shared by macro and
;; language producers.
;;
;; defined-table : immutable hash[defined-sym -> (source-symbol . scope-ids)]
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
  (define base-id (datum->syntax base-stx sym))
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

;; The universal binding identity.
(define (hname? x) (tagged-list? x 'hname))
(define (hname space id spelling) (list 'hname space id spelling))
(define (hname-space h) (list-ref h 1))
(define (hname-id h) (list-ref h 2))
(define (hname-spelling h) (list-ref h 3))

(define (hname=? a b)
  (and (hname? a)
       (hname? b)
       (eq? (hname-space a) (hname-space b))
       (equal? (hname-id a) (hname-id b))))

(define (hname->datum hn)
  (define id (hname-id hn))
  (cond
    [(module-id? id)
     (list 'module-ref (module-id-path id) (module-id-phase id) (module-id-defined-sym id))]
    [(key? id) (list 'local-ref (key-name id) (key-id id))]
    [else id]))

(define (hname-display h [default "?"])
  (cond
    [(hname? h) (or (hname-spelling h) default)]
    [else default]))

;; ---------------------------------------------------------------------------
;; bindings

(define (binding? x) (tagged-list? x 'binding))
(define (binding kind payload hname) (list 'binding kind payload hname))
(define raw-binding binding)
(define (binding-kind b) (list-ref b 1))
(define (binding-payload b) (list-ref b 2))
(define (binding-hname b) (list-ref b 3))

(define (default-hname kind payload)
  (case kind
    [(core-form) (hname 'core payload (and (symbol? payload) payload))]
    [(primitive) (hname 'primitive payload (and (symbol? payload) payload))]
    [(variable)
     (if (key? payload)
         (hname 'value payload (key-name payload))
         (hname 'value payload #f))]
    [(transformer)
     (cond
       [(and (pair? payload) (hname? (car payload))) (car payload)]
       ;; Callers that need a distinct transformer identity pass an explicit
       ;; hname; prelude bindings are named explicitly in initial-env.
       [else (hname 'macro 'anonymous-transformer 'transformer)])]
    [(type) (hname 'type payload #f)]
    [(label) (hname 'label payload #f)]
    [else (hname 'value payload #f)]))

(define (make-binding kind payload [hname #f])
  (binding kind payload (or hname (default-hname kind payload))))

(define (binding-identity=? a b)
  (and (binding? a)
       (binding? b)
       (hname=? (binding-hname a) (binding-hname b))))

;; ---------------------------------------------------------------------------
;; binding tables

(define (binding-table-for world sc phase space)
  (define tbl (scope-table world sc))
  (define phase-tbl (hash-ref! tbl phase (lambda () (make-hash))))
  (hash-ref! phase-tbl space (lambda () (make-hash))))

;; add-binding! : scope-world x scope-set x space x symbol x binding [phase] [replace?]
(define (add-binding! world scopes space sym b [phase phase-runtime] [replace? #f])
  (unless (scope-set? scopes) (raise-argument-error 'add-binding! "scope-set?" scopes))
  (unless (memq space '(value type macro label))
    (raise-argument-error 'add-binding! "(or/c 'value 'type 'macro 'label)" space))
  (unless (symbol? sym) (raise-argument-error 'add-binding! "symbol?" sym))
  (unless (binding? b) (raise-argument-error 'add-binding! "binding?" b))
  (define max-sc (scope-set-max scopes))
  (unless max-sc
    (error 'add-binding! "cannot bind in an empty scope set: ~a" sym))
  (define space-tbl (binding-table-for world max-sc phase space))
  (define sym-tbl (hash-ref! space-tbl sym (lambda () (make-hash))))
  (define ids (scope-set-ids scopes))
  (cond
    [(hash-has-key? sym-tbl ids)
     (if replace?
         (hash-set! sym-tbl ids b)
         (error 'add-binding!
                "duplicate definition of ~a at phase ~a space ~a with scope set ~a"
                sym phase space ids))]
    [else (hash-set! sym-tbl ids b)])
  b)

;; resolve : scope-world x stx x phase x space x initial-lookup
;;          -> binding | #f | 'ambiguous
(define (resolve world id phase space initial-lookup)
  (unless (identifier? id)
    (raise-argument-error 'resolve "identifier?" id))
  (unless (memq space '(value type macro label))
    (raise-argument-error 'resolve "(or/c 'value 'type 'macro 'label)" space))
  (define id-scopes (stx-scopes id))
  (define id-ids (scope-set-ids id-scopes))
  (define sym (stx-e id))

  (define candidates
    (append*
     (for/list ([sc (in-list (scope-set-scopes id-scopes))])
       (define space-tbl (binding-table-for world sc phase space))
       (define sym-tbl (hash-ref space-tbl sym #f))
       (if sym-tbl
           (for/list ([pr (in-list (hash->list sym-tbl))]
                      #:when (ids-subset? (car pr) id-ids))
             pr)
           '()))))

  (cond
    [(null? candidates)
     (and initial-lookup (initial-lookup phase space sym))]
    [else
     (define maximal
       (filter (lambda (cand)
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

;; ---------------------------------------------------------------------------
;; identifier equality

(define (identifier-hname world id phase space initial-lookup)
  (define b (resolve world id phase space initial-lookup))
  (cond
    [(eq? b 'ambiguous) 'ambiguous]
    [(binding? b) (binding-hname b)]
    [else #f]))

(define (resolve-value-hname world id)
  (identifier-hname world id phase-runtime 'value (lambda (_p _s _n) #f)))

(define (free-identifier=? world a b [phase phase-runtime] [space 'value] [initial-lookup #f])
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
     (define abs (map (lambda (sp) (lookup a sp)) spaces))
     (define bbs (map (lambda (sp) (lookup b sp)) spaces))
     (define any-a? (ormap binding? abs))
     (define any-b? (ormap binding? bbs))
     (cond
       [(and (not any-a?) (not any-b?)) (eq? (stx-e a) (stx-e b))]
       [(or (not any-a?) (not any-b?)) #f]
       [else
        (for/and ([ba (in-list abs)] [bb (in-list bbs)])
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
     (raise-argument-error 'free-identifier=? "(or/c 'value 'type 'macro 'label 'all)" space)]))

(define (bound-identifier=? a b [phase phase-runtime])
  (and (identifier? a)
       (identifier? b)
       (eq? (stx-e a) (stx-e b))
       (scope-set=? (stx-scopes a) (stx-scopes b))))

;; ---------------------------------------------------------------------------
;; datum->syntax

(define (datum->syntax ctx d)
  (define sc (if (stx? ctx) (stx-scopes ctx) empty-scope-set))
  (define loc (and (stx? ctx) (stx-srcloc ctx)))
  (define props (if (stx? ctx) (stx-props ctx) (hash)))
  (let rebuild ([d d])
    (cond
      [(stx? d) d]
      [(pair? d) (stx (cons (rebuild (car d)) (rebuild (cdr d))) sc loc props)]
      [(vector? d) (stx (for/vector ([x (in-vector d)]) (rebuild x)) sc loc props)]
      ;; a host empty list is the core empty list
      [(null? d) (make-syntax-nil sc loc props)]
      [else (stx d sc loc props)])))
