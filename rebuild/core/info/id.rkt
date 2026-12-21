#lang racket/base

;; Entity IDs, hygienic names, scopes, and labels.
;; Identity equality never includes display spelling.

(provide (struct-out scope)
         (struct-out scope-set)
         (struct-out module-key)
         (struct-out local-key)
         (struct-out hname)
         (struct-out symbol-id)
         (struct-out local-id)
         (struct-out field-key)
         (struct-out field-id)
         (struct-out label)
         (struct-out module-id)
         (struct-out function-id)
         (struct-out global-id)
         (struct-out type-id)
         (struct-out ast-id)
         (struct-out place-id)
         (struct-out syntax-tree-id)
         (struct-out syntax-node-id)
         (struct-out program-id)
         (struct-out world-id)
         (struct-out image-id)
         (struct-out diagnostic-id)
         make-scope make-scope-set
         empty-scope-set scope-set-empty? scope-set-member?
         scope-set-add scope-set-remove scope-set-flip
         scope-set-subset? scope-set=? scope-set-max scope-set-max-id
         scope-set-key scope-set-key-subset?
         make-module-key make-local-key
         make-hname hname=? hname-space hname-key hname-spelling
         hname->datum
         make-symbol-id symbol-id=? symbol-id->datum
         make-local-id local-id=? local-id->datum
         make-field-key make-field-id field-id=? field-id->datum
         make-label label->chain label->datum label=?
         module-path=? module-id=? 
         make-function-id function-id=? function-id->datum
         make-global-id global-id=? global-id->datum
         make-type-id type-id=? type-id->datum
         make-ast-id ast-id=?
         make-place-id place-id=?
         make-syntax-tree-id make-syntax-node-id syntax-node-id=?
         make-program-id make-world-id make-image-id
         next-diagnostic-id! make-diagnostic-id diagnostic-id=?
         entity-id? entity-id->datum)

(require racket/list
         "srcloc.rkt")

;; ---------------------------------------------------------------------------
;; scopes

(struct scope (id key kind interned?) #:transparent)

(struct scope-set (scopes ids count code) #:transparent)

(define (make-scope-key id)
  (define x (bitwise-and id #x3fffffff))
  (bitwise-and
   (bitwise-xor (+ (* x #x9e3779b1) (arithmetic-shift id -11)) #x5bd1e995)
   #x3fffffff))

(define (make-scope id kind [interned? #f])
  (scope id (make-scope-key id) kind interned?))

(define empty-scope-set (scope-set '() '() 0 0))

(define (make-scope-set scopes)
  (define sorted
    (sort (remove-duplicates scopes #:key scope-id)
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
  (and (scope? sc) (and (memv (scope-id sc) (scope-set-ids s)) #t)))

(define (scope-set-add s sc)
  (if (scope-set-member? s sc) s (make-scope-set (cons sc (scope-set-scopes s)))))

(define (scope-set-remove s sc)
  (if (not (scope-set-member? s sc))
      s
      (make-scope-set
       (filter (lambda (x) (not (= (scope-id x) (scope-id sc))))
               (scope-set-scopes s)))))

(define (scope-set-flip s sc)
  (if (scope-set-member? s sc) (scope-set-remove s sc) (scope-set-add s sc)))

(define (ids-subset? a b)
  (let loop ([a a] [b b])
    (cond
      [(null? a) #t]
      [(null? b) #f]
      [(= (car a) (car b)) (loop (cdr a) (cdr b))]
      [(< (car a) (car b)) (loop a (cdr b))]
      [else #f])))

(define (scope-set-subset? a b)
  (or (eq? a b) (ids-subset? (scope-set-ids a) (scope-set-ids b))))

(define (scope-set=? a b)
  (or (eq? a b)
      (and (= (scope-set-count a) (scope-set-count b))
           (= (scope-set-code a) (scope-set-code b))
           (equal? (scope-set-ids a) (scope-set-ids b)))))

(define (scope-set-max s)
  (define scs (scope-set-scopes s))
  (and (pair? scs)
       (or (for/first ([sc (in-list scs)] #:unless (scope-interned? sc)) sc)
           (car scs))))

(define (scope-set-max-id s)
  (and (pair? (scope-set-ids s)) (car (scope-set-ids s))))

(define (scope-set-key s) (scope-set-ids s))
(define scope-set-key-subset? ids-subset?)

;; ---------------------------------------------------------------------------
;; hygienic names and keys

(struct module-key (path phase defined-sym) #:transparent)
(struct local-key (name id) #:transparent)
(struct hname (space key spelling) #:transparent)

(define (make-module-key path phase defined-sym)
  (module-key path phase defined-sym))

(define (make-local-key name id) (local-key name id))
(define (make-hname space key spelling) (hname space key spelling))

(define (hname=? a b)
  (and (hname? a) (hname? b)
       (eq? (hname-space a) (hname-space b))
       (equal? (hname-key a) (hname-key b))))

(define (hname->datum h)
  (list 'hname
        (hname-space h)
        (let ([k (hname-key h)])
          (cond
            [(module-key? k) (list 'module-key (module-key-path k)
                                   (module-key-phase k)
                                   (module-key-defined-sym k))]
            [(local-key? k) (list 'local-key (local-key-name k)
                                  (local-key-id k))]
            [else k]))
        (hname-spelling h)))

;; stable resolved references

(struct symbol-id (module space phase defined-sym) #:transparent)
(struct local-id (owner key name) #:transparent)
(struct field-key (name scope-ids) #:transparent)
(struct field-id (struct-type-id key) #:transparent)

(define (make-symbol-id module space phase defined-sym)
  (symbol-id module space phase defined-sym))
(define (symbol-id=? a b) (equal? a b))
(define (symbol-id->datum s)
  (list 'symbol-id (module-id->datum (symbol-id-module s))
        (symbol-id-space s) (symbol-id-phase s) (symbol-id-defined-sym s)))

(define (make-local-id owner key name) (local-id owner key name))
(define (local-id=? a b) (equal? a b))
(define (local-id->datum l)
  (list 'local-id (local-key-name (local-id-key l))
        (local-key-id (local-id-key l))
        (local-id-name l)))

(define (make-field-key name scope-ids) (field-key name scope-ids))
(define (make-field-id struct-type-id key) (field-id struct-type-id key))
(define (field-id=? a b) (equal? a b))
(define (field-id->datum f)
  (list 'field-id
        (type-id->datum (field-id-struct-type-id f))
        (list 'field-key (field-key-name (field-id-key f))
              (field-key-scope-ids (field-id-key f)))))

;; ---------------------------------------------------------------------------
;; labels

(struct label (parts) #:transparent)

(define (make-label parts)
  (label (if (list? parts) parts (list parts))))

(define (label->chain l)
  (if (label? l)
      (append*
       (for/list ([p (in-list (label-parts l))])
         (if (label? p) (label->chain p) (list p))))
      (if (list? l) l (list l))))

(define (label->datum l) (label->chain l))
(define (label=? a b) (equal? (label->chain a) (label->chain b)))

;; ---------------------------------------------------------------------------
;; entity ids

(struct module-id (path lang) #:transparent)
(struct function-id (module symbol) #:transparent)
(struct global-id (module symbol) #:transparent)
(struct type-id (kind symbol-id name) #:transparent)
(struct ast-id (function index) #:transparent)
(struct place-id (function index) #:transparent)
(struct syntax-tree-id (module generation) #:transparent)
(struct syntax-node-id (tree index) #:transparent)
(struct program-id (key) #:transparent)
(struct world-id (name) #:transparent)
(struct image-id (name) #:transparent)
(struct diagnostic-id (index) #:transparent)

(define (module-path=? a b) (equal? a b))
(define (module-id=? a b)
  (and (module-id? a) (module-id? b)
       (module-path=? (module-id-path a) (module-id-path b))
       (eq? (module-id-lang a) (module-id-lang b))))

(define (module-id->datum m)
  (list 'module-id (module-id-path m) (module-id-lang m)))

(define (make-function-id module symbol) (function-id module symbol))
(define (function-id=? a b) (equal? a b))
(define (function-id->datum f)
  (list 'function-id (module-id->datum (function-id-module f))
        (symbol-id->datum (function-id-symbol f))))

(define (make-global-id module symbol) (global-id module symbol))
(define (global-id=? a b) (equal? a b))
(define (global-id->datum g)
  (list 'global-id (module-id->datum (global-id-module g))
        (symbol-id->datum (global-id-symbol g))))

(define (make-type-id kind symbol-id name) (type-id kind symbol-id name))
(define (type-id=? a b) (equal? a b))
(define (type-id->datum t)
  (cond
    [(type-id? t)
     (list 'type-id (type-id-kind t)
           (and (type-id-symbol-id t) (symbol-id->datum (type-id-symbol-id t)))
           (type-id-name t))]
    [(symbol? t) (list 'builtin-type t)]
    [else
     (list 'builtin-type
           (if (symbol? t) t (format "~a" t)))]))

(define (make-ast-id function index) (ast-id function index))
(define (ast-id=? a b) (equal? a b))
(define (make-place-id function index) (place-id function index))
(define (place-id=? a b) (equal? a b))
(define (make-syntax-tree-id module generation) (syntax-tree-id module generation))
(define (make-syntax-node-id tree index) (syntax-node-id tree index))
(define (syntax-node-id=? a b) (equal? a b))
(define (make-program-id key) (program-id key))
(define (make-world-id name) (world-id name))
(define (make-image-id name) (image-id name))

(define diagnostic-counter 0)
(define (next-diagnostic-id!)
  (begin0 (diagnostic-id diagnostic-counter)
          (set! diagnostic-counter (add1 diagnostic-counter))))
(define (make-diagnostic-id n) (diagnostic-id n))
(define (diagnostic-id=? a b) (equal? a b))

(define (entity-id? x)
  (or (module-id? x) (symbol-id? x) (local-id? x) (type-id? x)
      (function-id? x) (global-id? x) (ast-id? x) (place-id? x)
      (syntax-tree-id? x) (syntax-node-id? x) (program-id? x)
      (world-id? x) (image-id? x) (field-id? x) (diagnostic-id? x)
      (source-id? x)))

(define (entity-id->datum x)
  (cond
    [(module-id? x) (module-id->datum x)]
    [(symbol-id? x) (symbol-id->datum x)]
    [(local-id? x) (local-id->datum x)]
    [(type-id? x) (type-id->datum x)]
    [(function-id? x) (function-id->datum x)]
    [(global-id? x) (global-id->datum x)]
    [(field-id? x) (field-id->datum x)]
    [(ast-id? x) (list 'ast-id (function-id->datum (ast-id-function x))
                       (ast-id-index x))]
    [(place-id? x) (list 'place-id (function-id->datum (place-id-function x))
                         (place-id-index x))]
    [(syntax-node-id? x)
     (list 'syntax-node-id
           (let ([t (syntax-node-id-tree x)])
             (list (module-id->datum (syntax-tree-id-module t))
                   (syntax-tree-id-generation t)))
           (syntax-node-id-index x))]
    [(program-id? x) (list 'program-id (program-id-key x))]
    [(world-id? x) (list 'world-id (world-id-name x))]
    [(image-id? x) (list 'image-id (image-id-name x))]
    [(diagnostic-id? x) (list 'diagnostic-id (diagnostic-id-index x))]
    [(source-id? x) (list 'source-id (source-id-kind x) (source-id-value x))]
    [else x]))
