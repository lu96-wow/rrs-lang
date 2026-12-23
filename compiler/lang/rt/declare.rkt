#lang racket/base

;; rt declaration pass: expanded macro-modules -> declared rt program.
;;
;; Owns module binding identities, require/provide/replace projection,
;; nominal struct/layout declarations, function/global signatures, lambda-ptr
;; sugar, entry selection, init-kind classification, and deterministic labels.

(provide declare-rt-program
         declare-rt-module
         parse-type
         parse-param
         classify-global-init-kind)

(require racket/list
         racket/string
         racket/vector
         racket/set
         "../../common/api.rkt"
         "../../common/diagnostics.rkt"
         "../../macro/model.rkt"
         "types.rkt"
         "declarations.rkt"
         "diagnostic.rkt")

(define default-module-path (datum->module-path '#%rt-default-syntax))

(define (stx-elems who x)
  (define els (syntax-list-elements x))
  (unless els
    (parse-error who "expected proper syntax list" x))
  els)

(define (head-sym x) (syntax-head-symbol x))

(define (reserved-value-name? sym)
  (memq sym '(else =>)))

(define (ensure-bindable-name! who name-stx)
  (when (and (identifier? name-stx)
             (reserved-value-name? (stx-e name-stx)))
    (parse-error who
                 (format "reserved rt keyword cannot be bound: ~a" (stx-e name-stx))
                 name-stx)))
(define (normalize-path p) (datum->module-path p))
(define (name-key space name) (cons space name))

;; ---------------------------------------------------------------------------
;; type syntax

(define (parse-type who ty-stx form [type-env (make-hash)])
  (cond
    [(identifier? ty-stx)
     (define sym (stx-e ty-stx))
     (cond
       [(memq sym rt-primitive-type-names) sym]
       [(hash-ref type-env sym #f)
        => (lambda (tid) (struct-type tid))]
       [else
        (parse-error who (format "unknown rt type: ~a" sym) ty-stx)])]
    [(syntax-pair? ty-stx)
     (define els (stx-elems who ty-stx))
     (define head (and (pair? els) (identifier? (car els)) (stx-e (car els))))
     (case head
       [(ptr)
        (unless (= (length els) 2)
          (parse-error who "ptr type must be (ptr type)" ty-stx))
        (ptr-type (parse-type who (cadr els) form type-env))]
       [(array)
        (unless (= (length els) 3)
          (parse-error who "array type must be (array type n)" ty-stx))
        (define n-stx (caddr els))
        (define n (stx-e n-stx))
        (unless (and (exact-integer? n) (> n 0))
          (parse-error who "array length must be a positive integer literal" ty-stx))
        (define elem (parse-type who (cadr els) form type-env))
        (unless (rt-storable-type? elem)
          (parse-error who "array element type cannot store a value" (cadr els)))
        (array-type elem n)]
       [(lambda-ptr)
        (unless (and (= (length els) 3) (syntax-list? (cadr els)))
          (parse-error who "lambda-ptr type must be (lambda-ptr (type ...) ret)" ty-stx))
        (define param-els (stx-elems who (cadr els)))
        (define params
          (for/vector ([p (in-list param-els)])
            (define pt (parse-type who p form type-env))
            (unless (rt-storable-type? pt)
              (parse-error who "lambda-ptr parameter type cannot store a value" p))
            pt))
        (define ret (parse-type who (caddr els) form type-env))
        (unless (rt-return-type? ret)
          (parse-error who "lambda-ptr return type is not a valid return type"
                       (caddr els)))
        (lambda-ptr-type params ret)]
       [(struct)
        (parse-error who "v1 struct type syntax is a bare declared struct name" ty-stx)]
       [else
        (parse-error who
                     (format "unsupported rt type form: ~s" (stx->datum ty-stx))
                     ty-stx)])]
    [else
     (parse-error who
                  (format "expected rt type, got ~s" (stx->datum ty-stx))
                  ty-stx)]))

(define (parse-param who index stx type-env)
  (define els (stx-elems who stx))
  (unless (= (length els) 2)
    (parse-error who "parameter must be (type name)" stx))
  (define ty (parse-type who (car els) stx type-env))
  (unless (rt-storable-type? ty)
    (parse-error who "parameter type cannot store a value" (car els)))
  (define name-stx (cadr els))
  (unless (identifier? name-stx)
    (parse-error who "parameter name must be an identifier" name-stx))
  (ensure-bindable-name! who name-stx)
  (param-decl index #f (stx-e name-stx) ty (stx-scopes name-stx) (stx-srcloc stx)))

;; ---------------------------------------------------------------------------
;; top-level events

(struct event (kind form replace? index loc) #:transparent)

(define (flatten-module-forms who forms)
  (define counter (box 0))
  (define out '())
  (define (walk f replace?)
    (define h (head-sym f))
    (cond
      [(eq? h 'replace)
       (define els (stx-elems who f))
       (unless (= (length els) 2)
         (parse-error who "replace must wrap exactly one top-level form" f))
       (walk (cadr els) #t)]
      [(eq? h 'begin)
       (define els (stx-elems who f))
       (for ([sub (in-list (cdr els))])
         (walk sub replace?))]
      [else
       (define i (unbox counter))
       (set-box! counter (add1 i))
       (set! out (cons (event h f replace? i (stx-srcloc f)) out))]))
  (for ([f (in-list forms)]) (walk f #f))
  (reverse out))

;; ---------------------------------------------------------------------------
;; visible bindings and protocol projection

(define (visible-find visible space name)
  (hash-ref visible (name-key space name) #f))

(define (visible-remove! visible entries-box space name)
  (define k (name-key space name))
  (define old (hash-ref visible k #f))
  (when old
    (hash-remove! visible k)
    (define old-id (rt-binding-id old))
    (define old-name (rt-binding-name old))
    (set-box! entries-box
              (filter (lambda (b)
                        (not (and (eq? (rt-binding-space b) space)
                                  (eq? (rt-binding-name b) old-name)
                                  (binding-id=? (rt-binding-id b) old-id))))
                      (unbox entries-box)))))

(define (visible-add! who visible entries-box binding replace? form)
  (define space (rt-binding-space binding))
  (define name (rt-binding-name binding))
  (define k (name-key space name))
  (define old (hash-ref visible k #f))
  (cond
    [(and old (not replace?))
     (parse-error who (format "conflicting rt ~a binding: ~a" space name) form)]
    [else
     (when old (visible-remove! visible entries-box space name))
     (hash-set! visible k binding)
     (set-box! entries-box (append (unbox entries-box) (list binding)))]))

(define (provider-exports exports-by-key path who form)
  (or (hash-ref exports-by-key (module-path-key (normalize-path path)) #f)
      (parse-error who
                   (format "require of unknown rt module ~a"
                           (module-path->datum (normalize-path path)))
                   form)))

(define (project-require-spec who spec exports-by-key)
  ;; Returns a list of (list space local-name provider-binding).  Specs compose
  ;; like Racket require specs: prefix-in / only-in / except-in / rename-in may
  ;; wrap any inner require-spec, and combine-in concatenates projections.
  (define (find-hits entries name-spec form)
    (define sp (name-spec-space name-spec))
    (define nm (name-spec-name name-spec))
    (define hits
      (for/list ([x (in-list entries)]
                 #:when (and (or (not sp) (eq? sp (car x)))
                             (eq? nm (cadr x))))
        x))
    (when (null? hits)
      (parse-error who
                   (if sp
                       (format "module export not found: ~a ~a" sp nm)
                       (format "module export not found: ~a" nm))
                   form))
    hits)
  (define (project s)
    (cond
      [(req-path? s)
       (define exs (provider-exports exports-by-key (req-path-path s) who s))
       (for/list ([e (in-vector exs)])
         (list (module-export-space e)
               (module-export-name e)
               (module-export-binding e)))]
      [(req-combine? s)
       (append* (for/list ([inner (in-list (req-combine-specs s))])
                  (project inner)))]
      [(req-prefix? s)
       (define pfx (req-prefix-prefix s))
       (for/list ([x (in-list (project (req-prefix-inner s)))])
         (list (car x)
               (string->symbol (format "~a~a" pfx (cadr x)))
               (caddr x)))]
      [(req-only? s)
       (define inner (project (req-only-inner s)))
       (append*
        (for/list ([n (in-list (req-only-names s))])
          (find-hits inner n s)))]
      [(req-except? s)
       (define inner (project (req-except-inner s)))
       (define drops
         (for/list ([n (in-list (req-except-names s))])
           (find-hits inner n s)
           (cons (name-spec-space n) (name-spec-name n))))
       (for/list ([x (in-list inner)]
                  #:unless (for/or ([d (in-list drops)])
                             (and (or (not (car d)) (eq? (car d) (car x)))
                                  (eq? (cdr d) (cadr x)))))
         x)]
      [(req-rename? s)
       (define inner (project (req-rename-inner s)))
       (append*
        (for/list ([pr (in-list (req-rename-pairs s))])
          (define old (car pr))
          (define new (cadr pr))
          (for/list ([x (in-list (find-hits inner old s))])
            (list (car x) new (caddr x)))))]
      [(req-for-phase? s)
       (if (phase=? (req-for-phase-phase s) phase-runtime)
           (append* (for/list ([inner (in-list (req-for-phase-specs s))])
                      (project inner)))
           '())]
      [else (parse-error who "unsupported require spec" s)]))
  (project spec))

;; ---------------------------------------------------------------------------
;; struct declarations

(struct raw-field-spec (name-stx name type-stx off-stx loc) #:transparent)
(struct raw-struct-spec
  (name name-stx type-id kind fields size-stx align-stx loc form index replace?)
  #:transparent)

(define (parse-struct-form who ev type-env)
  (define form (event-form ev))
  (define els (stx-elems who form))
  (define kind (if (eq? (head-sym form) 'struct) 'natural 'explicit))
  (define name-stx (cadr els))
  (unless (identifier? name-stx)
    (parse-error who "struct name must be an identifier" name-stx))
  (define name (stx-e name-stx))
  (define (parse-fields field-els want-off?)
    (for/list ([fs (in-list field-els)])
      (define fe (stx-elems who fs))
      (unless (= (length fe) (if want-off? 3 2))
        (parse-error who
                     (if want-off?
                         "layout field must be (type name offset)"
                         "struct field must be (type name)")
                     fs))
      (define fname-stx (cadr fe))
      (unless (identifier? fname-stx)
        (parse-error who "field name must be an identifier" fname-stx))
      (raw-field-spec fname-stx (stx-e fname-stx) (car fe)
                      (and want-off? (caddr fe))
                      (stx-srcloc fs))))
  (case kind
    [(natural)
     (unless (= (length els) 3)
       (parse-error who "struct must be (struct S ((type field) ...))" form))
     (raw-struct-spec name name-stx #f kind
                      (parse-fields (stx-elems who (caddr els)) #f)
                      #f #f (stx-srcloc form) form (event-index ev)
                      (event-replace? ev))]
    [else
     (unless (= (length els) 5)
       (parse-error who
                    "layout-struct must be (layout-struct S (size N) (align N) ((type field off) ...))"
                    form))
     (define size-clause (stx-elems who (caddr els)))
     (define align-clause (stx-elems who (cadddr els)))
     (unless (and (= (length size-clause) 2)
                  (eq? (head-sym (caddr els)) 'size))
       (parse-error who "layout-struct size clause must be (size N)" (caddr els)))
     (unless (and (= (length align-clause) 2)
                  (eq? (head-sym (cadddr els)) 'align))
       (parse-error who "layout-struct align clause must be (align N)" (cadddr els)))
     (raw-struct-spec name name-stx #f kind
                      (parse-fields (stx-elems who (car (cddddr els))) #t)
                      (cadr size-clause) (cadr align-clause)
                      (stx-srcloc form) form (event-index ev)
                      (event-replace? ev))]))

(define (check-unique-fields! who sp)
  (define seen (make-hash))
  (for ([f (in-list (raw-struct-spec-fields sp))])
    (define nm (raw-field-spec-name f))
    (when (hash-has-key? seen nm)
      (parse-error who (format "duplicate struct field: ~a" nm)
                   (raw-field-spec-name-stx f)))
    (hash-set! seen nm #t)))

(define (build-struct-decls who path specs visible entries-box fresh-symbol!)
  ;; Apply replace/conflicts, allocate type-ids and resolve effective specs.
  (define effective (make-hash)) ; name -> raw-struct-spec with type-id
  (define order '())
  (for ([sp (in-list specs)])
    (define nm (raw-struct-spec-name sp))
    (define old (hash-ref effective nm #f))
    (cond
      [(and old (not (raw-struct-spec-replace? sp)))
       (parse-error who (format "duplicate rt type definition: ~a" nm)
                    (raw-struct-spec-form sp))]
      [else
       (when old
         (set! order (filter (lambda (s) (not (eq? (raw-struct-spec-name s) nm)))
                             order)))
       (define defined-sym
         (if (raw-struct-spec-replace? sp) (fresh-symbol! nm #t) nm))
       (define tid (type-id (binding-id path 'runtime defined-sym)))
       (define sp* (struct-copy raw-struct-spec sp [type-id tid]))
       (hash-set! effective nm sp*)
       (set! order (append order (list sp*)))]))
  (define type-name->tid (make-hash))
  ;; Seed with imported type bindings visible in this module.
  (for ([(k b) (in-hash visible)]
        #:when (eq? (car k) 'type))
    (define decl (rt-binding-decl b))
    (when (binding-decl-type? decl)
      (hash-set! type-name->tid (cdr k)
                 (binding-decl-type-type-id decl))))
  (for ([(nm sp) (in-hash effective)])
    (hash-set! type-name->tid nm (raw-struct-spec-type-id sp)))
  (define structs (make-hash))
  (define state (make-hash))
  (define (compute! sp)
    (define tid (raw-struct-spec-type-id sp))
    (case (hash-ref state tid 'new)
      [(done) (hash-ref structs tid)]
      [(visiting)
       (parse-error who
                    (format "by-value recursive struct is illegal: ~a"
                            (raw-struct-spec-name sp))
                    (raw-struct-spec-form sp))]
      [else
       (hash-set! state tid 'visiting)
       (check-unique-fields! who sp)
       (define field-types
         (for/vector ([fs (in-list (raw-struct-spec-fields sp))])
           (define ft (parse-type who (raw-field-spec-type-stx fs)
                                  (raw-struct-spec-form sp) type-name->tid))
           (unless (rt-storable-type? ft)
             (parse-error who "struct field type cannot store a value"
                          (raw-field-spec-type-stx fs)))
           ft))
       (define lookup
         (lambda (want-tid)
           (define target
             (for/first ([s (in-list order)]
                         #:when (type-id=? (raw-struct-spec-type-id s) want-tid))
               s))
           (and target
                (let ([d (compute! target)])
                  (cons (struct-decl-size d) (struct-decl-align d))))))
       (define-values (size align offsets)
         (if (eq? (raw-struct-spec-kind sp) 'natural)
             (compute-natural-layout field-types lookup)
             (let* ([size-stx (raw-struct-spec-size-stx sp)]
                    [align-stx (raw-struct-spec-align-stx sp)]
                    [size-val (and (stx? size-stx) (stx-e size-stx))]
                    [align-val (and (stx? align-stx) (stx-e align-stx))])
               (unless (and (exact-integer? size-val) (>= size-val 0))
                 (parse-error who "layout-struct size must be a non-negative integer literal"
                              size-stx))
               (unless (and (exact-integer? align-val) (>= align-val 1))
                 (parse-error who "layout-struct align must be a positive integer literal"
                              align-stx))
               (define offs
                 (for/vector ([fs (in-list (raw-struct-spec-fields sp))])
                   (define o-stx (raw-field-spec-off-stx fs))
                   (define o (and (stx? o-stx) (stx-e o-stx)))
                   (unless (and (exact-integer? o) (>= o 0))
                     (parse-error who "layout field offset must be a non-negative integer literal"
                                  o-stx))
                   o))
               (define errs
                 (validate-explicit-layout size-val align-val field-types offs lookup))
               (unless (null? errs)
                 (parse-error who (car errs) (raw-struct-spec-form sp)))
               (values size-val align-val offs))))
       (define fields
         (for/vector ([fs (in-list (raw-struct-spec-fields sp))]
                      [ty (in-vector field-types)]
                      [off (in-vector offsets)])
           (field-decl (field-id tid (raw-field-spec-name fs))
                       (raw-field-spec-name fs) ty off
                       (raw-field-spec-loc fs))))
       (define d (struct-decl tid (raw-struct-spec-name sp) size align fields
                              (raw-struct-spec-kind sp)
                              (raw-struct-spec-loc sp)))
       (hash-set! structs tid d)
       (hash-set! state tid 'done)
       d]))
  (for ([sp (in-list order)]) (compute! sp))
  (values order structs type-name->tid))

;; ---------------------------------------------------------------------------
;; definitions

(struct def-item
  (kind form name-stx replace? index loc payload) ; kind-specific list
  #:transparent)

(define (parse-def-item who ev type-env)
  (define form (event-form ev))
  (define h (event-kind ev))
  (cond
    [(eq? h 'lambda-ptr)
     (define els (stx-elems who form))
     (unless (= (length els) 3)
       (parse-error who "lambda-ptr declaration must be (lambda-ptr p f)" form))
     (define p-stx (cadr els))
     (define f-stx (caddr els))
     (unless (and (identifier? p-stx) (identifier? f-stx))
       (parse-error who "lambda-ptr names must be identifiers" form))
     (ensure-bindable-name! who p-stx)
     (def-item 'lambda-ptr form p-stx (event-replace? ev) (event-index ev)
               (event-loc ev) (list f-stx))]
    [(eq? h 'define)
     (define els (stx-elems who form))
     (unless (and (>= (length els) 2) (eq? (head-sym form) 'define))
       (parse-error who "expected define form" form))
     (define head (cadr els))
     (define head-els (and (syntax-list? head) (stx-elems who head)))
     (unless (and head-els (pair? head-els))
       (parse-error who "define header must be a non-empty list" head))
     (cond
       ;; function: (define (f (τ x) ...) ret body ...)
       [(and (identifier? (car head-els))
             (or (= (length head-els) 1)
                 (not (identifier? (cadr head-els)))))
        (when (< (length els) 4)
          (parse-error who "function define requires return type and non-empty body" form))
        (define name-stx (car head-els))
        (ensure-bindable-name! who name-stx)
        (define params
          (for/list ([p (in-list (cdr head-els))] [i (in-naturals)])
            (parse-param who i p type-env)))
        (define seen (make-hash))
        (for ([p (in-list params)])
          (when (hash-has-key? seen (param-decl-name p))
            (parse-error who (format "duplicate rt parameter: ~a" (param-decl-name p)) form))
          (hash-set! seen (param-decl-name p) #t))
        (define ret (parse-type who (caddr els) form type-env))
        (unless (rt-return-type? ret)
          (parse-error who "function return type is not a valid return type"
                       (caddr els)))
        (define body-stxs (cdddr els))
        (def-item 'function form name-stx (event-replace? ev) (event-index ev)
                  (event-loc ev) (list params ret body-stxs))]
       ;; global: (define (τ x) [init])
       [else
        (unless (and (= (length head-els) 2)
                     (identifier? (cadr head-els))
                     (memq (length els) '(2 3)))
          (parse-error who
                       "expected (define (f (type x) ...) ret body ...) or (define (type x) [init])"
                       form))
        (define name-stx (cadr head-els))
        (ensure-bindable-name! who name-stx)
        (define ty (parse-type who (car head-els) form type-env))
        (unless (rt-storable-type? ty)
          (parse-error who "global type cannot store a value" (car head-els)))
        (define init-stx (and (= (length els) 3) (caddr els)))
        (def-item 'global form name-stx (event-replace? ev) (event-index ev)
                  (event-loc ev) (list ty init-stx))])]
    [else (parse-error who "not a definition form" form)]))

(define (classify-global-init-kind init-stx)
  (cond
    [(not init-stx) init-kind-loader-zero]
    [else
     (define v (and (stx? init-stx) (stx-e init-stx)))
     (cond
       [(and (exact-integer? v) (= v 0)) init-kind-loader-zero]
       [(eq? v #f) init-kind-loader-zero]
       [else init-kind-runtime-init])]))

(define (remove-own-by-id! functions globals bid)
  (values (filter (lambda (f) (not (binding-id=? (function-decl-id f) bid))) functions)
          (filter (lambda (g) (not (binding-id=? (global-decl-id g) bid))) globals)))

(define (find-function-signature visible name-stx)
  (define b (visible-find visible 'value (stx-e name-stx)))
  (and b
       (binding-decl-function? (rt-binding-decl b))
       (rt-signature
        (binding-decl-function-params (rt-binding-decl b))
        (binding-decl-function-ret (rt-binding-decl b)))))

;; ---------------------------------------------------------------------------
;; provide selection

(define (select-provide-spec who spec phase visible entries-box imports replace? form macro-names)
  (define (own-bindings)
    (filter (lambda (b) (eq? (rt-binding-origin b) 'defined))
            (unbox entries-box)))
  (cond
    [(provide-name? spec)
     (define sp (provide-name-space spec))
     (define nm (provide-name-id spec))
     (cond
       [(and sp (eq? sp 'macro)) '()]
       [(and sp (eq? sp 'label))
        (parse-error who "label-space provide is reserved and has no v1 bindings" form)]
       [sp
        (define b (visible-find visible sp nm))
        (if b
            (list (list sp nm b))
            (parse-error who (format "provide of undefined ~a binding: ~a" sp nm) form))]
       [else
        (define vals
          (for/list ([sp* (in-list '(value type))]
                     #:when (visible-find visible sp* nm))
            (list sp* nm (visible-find visible sp* nm))))
        (cond
          [(pair? vals) vals]
          ;; Macro-only exports are resolved/checked by the macro frontend;
          ;; they have no runtime binding record in rt declare.
          [(set-member? macro-names nm) '()]
          [else
           (parse-error who (format "provide of undefined binding: ~a" nm) form)])])]
    [(provide-all-defined? spec)
     (for/list ([b (in-list (own-bindings))])
       (list (rt-binding-space b) (rt-binding-name b) b))]
    [(provide-all-from? spec)
     (define paths (provide-all-from-paths spec))
     (define wanted (and (pair? paths) (map normalize-path paths)))
     (for/list ([imp (in-list imports)]
                #:when
                (let* ([b (caddr imp)]
                       [src (rt-binding-source-path b)])
                  (and (eq? (rt-binding-origin b) 'imported)
                       (or (not wanted)
                           (for/or ([w (in-list wanted)])
                             (module-path=? w src))))))
       (define b (caddr imp))
       (list (rt-binding-space b) (rt-binding-name b) b))]
    [(provide-struct-out? spec)
     (define nm (provide-struct-out-id spec))
     (define b (visible-find visible 'type nm))
     (if b
         (list (list 'type nm b))
         (parse-error who (format "struct-out of undefined type: ~a" nm) form))]
    [(provide-rename? spec)
     (append*
      (for/list ([pr (in-list (provide-rename-pairs spec))])
        (define inner (car pr))
        (define new-name (cadr pr))
        (for/list ([x (in-list (select-provide-spec who inner phase visible
                                                    entries-box imports replace? form
                                                    macro-names))])
          (list (car x) new-name (caddr x)))))]
    [(provide-prefix? spec)
     (define pfx (provide-prefix-prefix spec))
     (append*
      (for/list ([sub (in-list (provide-prefix-specs spec))])
        (for/list ([x (in-list (select-provide-spec who sub phase visible
                                                    entries-box imports replace? form
                                                    macro-names))])
          (list (car x)
                (string->symbol (format "~a~a" pfx (cadr x)))
                (caddr x)))))]
    [(provide-except? spec)
     (define selected
       (select-provide-spec who (provide-except-inner spec) phase visible
                            entries-box imports replace? form macro-names))
     (define drop
       (for/list ([n (in-list (provide-except-names spec))])
         (cons (name-spec-space n) (name-spec-name n))))
     (for/list ([x (in-list selected)]
                #:unless (for/or ([d (in-list drop)])
                           (and (or (not (car d)) (eq? (car d) (car x)))
                                (eq? (cdr d) (cadr x)))))
       x)]
    [(provide-combine? spec)
     (append*
      (for/list ([sub (in-list (provide-combine-specs spec))])
        (select-provide-spec who sub phase visible entries-box imports
                             replace? form macro-names)))]
    [(provide-for-phase? spec)
     (if (phase=? (provide-for-phase-phase spec) phase-runtime)
         (append*
          (for/list ([sub (in-list (provide-for-phase-specs spec))])
            (select-provide-spec who sub phase visible entries-box imports
                                 replace? form macro-names)))
         '())]
    [else (parse-error who "unsupported provide spec" spec)]))

;; ---------------------------------------------------------------------------
;; single module declaration

(define (declare-one-module who module exports-by-key)
  (define path (normalize-path (macro-module-path module)))
  (define forms (vector->list (macro-module-syntax module)))
  (define events (flatten-module-forms who forms))
  (define visible (make-hash))
  (define entries-box (box '()))
  (define imports '())
  (define dependencies '())
  (define macro-export-names
    (for*/set ([b (in-vector (macro-module-bindings module))]
               #:when (and (eq? (macro-binding-kind b) 'transformer)
                           (phase=? (macro-binding-phase b) phase-runtime)))
      (macro-binding-name b)))
  (for ([ev (in-list events)]
        #:unless (memq (event-kind ev)
                       '(require provide struct layout-struct define lambda-ptr entry)))
    (parse-error who
                 (format "unsupported rt top-level form (expressions are not allowed): ~a"
                         (event-kind ev))
                 (event-form ev)))
  ;; entry forms are validated shape/uniqueness in every module, even when the
  ;; module is not selected as the program entry module.
  (define entry-events
    (for/list ([ev (in-list events)] #:when (eq? (event-kind ev) 'entry))
      ev))
  (for ([ev (in-list entry-events)])
    (define els (stx-elems who (event-form ev)))
    (unless (and (= (length els) 2) (identifier? (cadr els)))
      (parse-error who "entry form must be (entry function)" (event-form ev))))
  (when (> (length entry-events) 1)
    (parse-error who "multiple (entry ...) forms in module" #f))
  (define defined-counter 0)
  (define (fresh-symbol! name replace?)
    (if replace?
        (begin (set! defined-counter (add1 defined-counter))
               (string->symbol (format "~a$r~a" name defined-counter)))
        name))

  ;; 1. requires
  (for ([ev (in-list events)] #:when (eq? (event-kind ev) 'require))
    (define form (event-form ev))
    (define specs (parse-require-form form))
    ;; Only runtime-phase leaves are runtime module dependencies; syntax/meta
    ;; require leaves belong to the macro frontend.
    (for ([spec (in-list specs)])
      (for ([item (in-list (require-spec-items spec phase-runtime))]
            #:when (phase=? (require-item-phase item) phase-runtime))
        (for ([dep (in-list (require-spec-paths (require-item-spec item)))])
          (unless (or (module-path=? dep default-module-path)
                      (module-path=? dep path)
                      (member dep dependencies module-path=?))
            (set! dependencies (append dependencies (list dep)))))))
    (define flat
      (append*
       (for/list ([spec (in-list specs)]
                  #:unless (for/and ([p (in-list (require-spec-paths spec))])
                             (module-path=? (normalize-path p) default-module-path)))
         (project-require-spec who spec exports-by-key))))
    (for ([imp (in-list flat)])
      (define space (car imp))
      (define local-name (cadr imp))
      (define pb (caddr imp))
      (cond
        [(memq space '(value type))
         (define b
           (rt-binding (rt-binding-id pb)
                       local-name
                       (rt-binding-decl pb)
                       'imported
                       (rt-binding-source-path pb)
                       space
                       empty-scope-set
                       (event-loc ev)))
         (define old (visible-find visible space local-name))
         (cond
           ;; Re-importing the same provider binding identity is idempotent.
           ;; A different identity with the same local name is a conflict and
           ;; requires an explicit (replace ...).
           [(and old
                 (not (event-replace? ev))
                 (binding-id=? (rt-binding-id old) (rt-binding-id b)))
            (void)]
           [else
            (visible-add! who visible entries-box b (event-replace? ev) form)
            (set! imports (append imports (list (list space local-name b))))])]
        [(eq? space 'label)
         (parse-error who "label-space require is reserved and has no v1 bindings" form)]
        [else (void)])))

  ;; 2. struct/layout declarations
  (define struct-specs
    (for/list ([ev (in-list events)] #:when (memq (event-kind ev) '(struct layout-struct)))
      ;; Use a temporary type-env for non-struct field type checks later; parse
      ;; shape first, types resolved during layout computation.
      (parse-struct-form who ev (make-hash))))
  (define-values (struct-order structs type-name->tid)
    (build-struct-decls who path struct-specs visible entries-box fresh-symbol!))
  (for ([sp (in-list struct-order)])
    (define nm (raw-struct-spec-name sp))
    (define tid (raw-struct-spec-type-id sp))
    (define bid (type-id-binding tid))
    (define b
      (rt-binding bid nm (binding-decl-type tid) 'defined path 'type
                  (stx-scopes (raw-struct-spec-name-stx sp))
                  (raw-struct-spec-loc sp)))
    (define old (visible-find visible 'type nm))
    (when (and old (not (raw-struct-spec-replace? sp)))
      (parse-error who (format "type name conflicts with imported binding: ~a" nm)
                   (raw-struct-spec-form sp)))
    (when old (visible-remove! visible entries-box 'type nm))
    (hash-set! visible (name-key 'type nm) b)
    (set-box! entries-box (append (unbox entries-box) (list b))))

  ;; 3. definitions (type environment includes imported and local structs)
  (define full-type-env (make-hash))
  (for ([(k b) (in-hash visible)]
        #:when (eq? (car k) 'type))
    (define decl (rt-binding-decl b))
    (when (binding-decl-type? decl)
      (hash-set! full-type-env (cdr k) (binding-decl-type-type-id decl))))
  (for ([(nm tid) (in-hash type-name->tid)])
    (hash-set! full-type-env nm tid))
  (define def-items
    (for/list ([ev (in-list events)]
               #:when (memq (event-kind ev) '(define lambda-ptr)))
      (parse-def-item who ev full-type-env)))
  ;; function signature prepass for forward lambda-ptr targets
  (define function-prepass (make-hash))
  (for ([di (in-list def-items)] #:when (eq? (def-item-kind di) 'function))
    (define payload (def-item-payload di))
    (define params (car payload))
    (define ret (cadr payload))
    ;; Last definition wins for target lookup; duplicates are diagnosed later.
    (hash-set! function-prepass (stx-e (def-item-name-stx di))
               (rt-signature (for/vector ([p (in-list params)]) (param-decl-type p))
                             ret)))

  (define own-functions '())
  (define own-globals '())
  (define order-index (make-hash))
  (for ([di (in-list def-items)])
    (define form (def-item-form di))
    (define name (stx-e (def-item-name-stx di)))
    (define replace? (def-item-replace? di))
    (define old (visible-find visible 'value name))
    (cond
      [(and old (not replace?))
       (parse-error who (format "duplicate rt value definition/import: ~a" name) form)]
      [else
       (when (and old replace?)
         (when (eq? (rt-binding-origin old) 'defined)
           (define-values (fs* gs*)
             (remove-own-by-id! own-functions own-globals (rt-binding-id old)))
           (set! own-functions fs*)
           (set! own-globals gs*))
         (visible-remove! visible entries-box 'value name))
       (define defined-sym (if replace? (fresh-symbol! name #t) name))
       (define bid (binding-id path 'runtime defined-sym))
       (hash-set! order-index bid (def-item-index di))
       (case (def-item-kind di)
         [(function)
          (define payload (def-item-payload di))
          (define params (car payload))
          (define ret (cadr payload))
          (define body-stxs (caddr payload))
          (define decl
            (function-decl bid name bid (label-function bid)
                           (list->vector params) ret
                           (list->vector body-stxs)
                           (def-item-loc di)))
          (set! own-functions (append own-functions (list decl)))
          (visible-add!
           who visible entries-box
           (rt-binding bid name
                       (binding-decl-function
                        (for/vector ([p (in-list params)]) (param-decl-type p))
                        ret)
                       'defined path 'value
                       (stx-scopes (def-item-name-stx di))
                       (def-item-loc di))
           #f form)]
         [(global)
          (define payload (def-item-payload di))
          (define ty (car payload))
          (define init-stx (cadr payload))
          (define ik (classify-global-init-kind init-stx))
          (define decl
            (global-decl bid name bid (label-global bid) ty init-stx ik
                         (def-item-loc di)))
          (set! own-globals (append own-globals (list decl)))
          (visible-add! who visible entries-box
                        (rt-binding bid name (binding-decl-global ty ik)
                                    'defined path 'value
                                    (stx-scopes (def-item-name-stx di))
                                    (def-item-loc di))
                        #f form)]
         [(lambda-ptr)
          (define payload (def-item-payload di))
          (define f-stx (car payload))
          (define target-name (stx-e f-stx))
          (define sig
            (or (hash-ref function-prepass target-name #f)
                (find-function-signature visible f-stx)
                (parse-error who
                             (format "lambda-ptr target is not a declared function: ~a"
                                     target-name)
                             f-stx)))
          (define ty
            (lambda-ptr-type (rt-signature-param-types sig)
                             (rt-signature-ret sig)))
          (define init-stx
            (make-syntax-list
             (list (datum->syntax/context form 'lambda-ptr-ref) f-stx)
             (stx-scopes form) (stx-srcloc form) (hash)))
          (define decl
            (global-decl bid name bid (label-global bid) ty init-stx
                         init-kind-runtime-init (def-item-loc di)))
          (set! own-globals (append own-globals (list decl)))
          (visible-add! who visible entries-box
                        (rt-binding bid name
                                    (binding-decl-global ty init-kind-runtime-init)
                                    'defined path 'value
                                    (stx-scopes (def-item-name-stx di))
                                    (def-item-loc di))
                        #f form)])]))

  (define visible-value-ids
    (for/set ([b (in-list (unbox entries-box))]
              #:when (and (eq? (rt-binding-space b) 'value)
                          (eq? (rt-binding-origin b) 'defined)))
      (rt-binding-id b)))
  (define functions
    (sort (filter (lambda (f) (set-member? visible-value-ids (function-decl-id f)))
                  own-functions)
          < #:key (lambda (f) (hash-ref order-index (function-decl-id f)))))
  (define globals
    (sort (filter (lambda (g) (set-member? visible-value-ids (global-decl-id g)))
                  own-globals)
          < #:key (lambda (g) (hash-ref order-index (global-decl-id g)))))

  ;; 4. provides
  (define exports (make-hash))
  (for ([ev (in-list events)] #:when (eq? (event-kind ev) 'provide))
    (define form (event-form ev))
    (define specs (parse-provide-form form))
    (define selected
      (append*
       (for/list ([spec (in-list specs)])
         (select-provide-spec who spec phase-runtime visible entries-box imports
                              (event-replace? ev) form macro-export-names))))
    (for ([x (in-list selected)])
      (define space (car x))
      (define nm (cadr x))
      (define b (caddr x))
      (define k (name-key space nm))
      (define old (hash-ref exports k #f))
      (cond
        [(and old (not (event-replace? ev))
              (not (binding-id=? (rt-binding-id (module-export-binding old))
                                 (rt-binding-id b))))
         (parse-error who (format "conflicting rt exports for ~a" nm) form)]
        [else
         (when old (hash-remove! exports k))
         (hash-set! exports k
                    (module-export space nm b
                                   (or (and (stx? form) (stx-srcloc form))
                                       (origin 'rt-declare 'export #f))))])))

  (define export-vec
    (list->vector
     (sort (hash-values exports)
           string<?
           #:key (lambda (e)
                   (format "~a:~a" (module-export-space e)
                           (module-export-name e))))))
  (define import-vec
    (list->vector
     (for/list ([imp (in-list imports)])
       (module-import (car imp) (cadr imp) (caddr imp) #f))))
  (define module-src (macro-module-source-form module))
  (define module-loc
    (or (and (stx? module-src) (stx-srcloc module-src))
        (origin 'rt-declare 'module #f)))
  (declared-module path (label-module-init path)
                   (list->vector (unbox entries-box))
                   type-name->tid structs
                   (list->vector functions)
                   (list->vector globals)
                   export-vec import-vec
                   (list->vector dependencies)
                   module-loc))

;; ---------------------------------------------------------------------------
;; program driver

(define (runtime-deps-of-module module)
  (define forms (vector->list (macro-module-syntax module)))
  (define events (flatten-module-forms 'rt-declare forms))
  (define path (normalize-path (macro-module-path module)))
  (define deps '())
  (for ([ev (in-list events)] #:when (eq? (event-kind ev) 'require))
    (for ([spec (in-list (parse-require-form (event-form ev)))])
      (for ([item (in-list (require-spec-items spec phase-runtime))]
            #:when (phase=? (require-item-phase item) phase-runtime))
        (for ([dep (in-list (require-spec-paths (require-item-spec item)))])
          (unless (or (module-path=? dep default-module-path)
                      (module-path=? dep path)
                      (member dep deps module-path=?))
            (set! deps (append deps (list dep))))))))
  deps)

(define (find-entry-function who entry-mod declared-entry-events)
  (define entry-syms
    (for/list ([ev (in-list declared-entry-events)]
               #:when (eq? (event-kind ev) 'entry))
      (define els (stx-elems who (event-form ev)))
      (unless (and (= (length els) 2) (identifier? (cadr els)))
        (parse-error who "entry form must be (entry function)" (event-form ev)))
      (stx-e (cadr els))))
  (define fns (declared-module-functions entry-mod))
  (define (own-function-by-name nm)
    (for/first ([f (in-vector fns)]
                #:when (eq? (function-decl-source-name f) nm))
      f))
  (cond
    [(pair? entry-syms)
     (when (> (length entry-syms) 1)
       (parse-error who "multiple (entry ...) forms in entry module" #f))
     (define nm (car entry-syms))
     (cond
       [(own-function-by-name nm)
        => (lambda (f)
             (values (function-decl-id f)
                     (function-decl-params f)))]
       [else
        (define b (visible-find
                   (for/hash ([x (in-vector (declared-module-bindings entry-mod))]
                              #:when (eq? (rt-binding-space x) 'value))
                     (values (name-key 'value (rt-binding-name x)) x))
                   'value nm))
        (if (and b (binding-decl-function? (rt-binding-decl b)))
            (values (rt-binding-id b)
                    (binding-decl-function-params (rt-binding-decl b)))
            (parse-error who (format "entry function not found: ~a" nm) #f))])]
    [else
     (when (zero? (vector-length fns))
       (parse-error who "entry rt module must define at least one function" #f))
     (define f (vector-ref fns 0))
     (values (function-decl-id f) (function-decl-params f))]))

(define (declare-rt-program modules [entry-path #f])
  (run-rt-pass
   (lambda ()
     (define who 'rt-declare)
     (define rt-mods
       (filter (lambda (m) (and (macro-module? m) (eq? (macro-module-lang m) 'rt)))
               modules))
     (define user-mods
       (filter (lambda (m)
                 (not (module-path=? (normalize-path (macro-module-path m))
                                     default-module-path)))
               rt-mods))
     (unless (pair? user-mods)
       (parse-error who "no rt module to compile" #f))
     (define path->mod (make-hash))
     (for ([m (in-list user-mods)])
       (define p (normalize-path (macro-module-path m)))
       (when (hash-has-key? path->mod (module-path-key p))
         (parse-error who (format "duplicate rt module: ~a" (module-path->datum p))
                      (macro-module-source-form m)))
       (hash-set! path->mod (module-path-key p) m))
     (define edges '())
     (for ([m (in-list user-mods)])
       (define p (normalize-path (macro-module-path m)))
       (for ([d (in-list (runtime-deps-of-module m))])
         (unless (hash-has-key? path->mod (module-path-key d))
           (parse-error who
                        (format "module ~a requires unknown rt module ~a"
                                (module-path->datum p) (module-path->datum d))
                        (macro-module-source-form m)))
         (set! edges (append edges (list (cons p d))))))
     (define ordered
       (topological-order
        (map normalize-path (map macro-module-path user-mods))
        edges
        #:key module-path-key
        #:error-name who
        #:cycle-label "rt module require"))
     (define exports-by-key (make-hash))
     (define declared (make-hash))
     (for ([p (in-list ordered)])
       (define m (hash-ref path->mod (module-path-key p)))
       (define dm (declare-one-module who m exports-by-key))
       (hash-set! declared (module-path-key p) dm)
       ;; Protocol projection needs both runtime value/type exports and
       ;; macro-space exports: require specs may legally mention (macro id) or
       ;; nest prefix-in/rename-in around macro names.  Macro entries are
       ;; ignored by runtime import binding creation below.
       (define macro-exports
         (for/list ([e (in-vector (macro-interface-exports
                                   (macro-module-interface m)))])
           (module-export 'macro (macro-export-name e) #f
                          (origin 'rt-declare 'export #f))))
       (hash-set! exports-by-key (module-path-key p)
                  (list->vector
                   (append (vector->list (declared-module-exports dm))
                           macro-exports))))
     (define entry-key
       (if entry-path
           (let ([ep (normalize-path entry-path)])
             (unless (hash-has-key? declared (module-path-key ep))
               (parse-error who
                            (format "entry module not found: ~a"
                                    (module-path->datum ep))
                            #f))
             (module-path-key ep))
           (module-path-key
            (normalize-path (macro-module-path (last user-mods))))))
     (define entry-mod (hash-ref declared entry-key))
     (define entry-m (hash-ref path->mod entry-key))
     (define entry-events
       (flatten-module-forms who (vector->list (macro-module-syntax entry-m))))
     (define-values (entry-fn-id entry-params)
       (find-entry-function who entry-mod entry-events))
     (define nparams
       (cond
         [(vector? entry-params) (vector-length entry-params)]
         [(list? entry-params) (length entry-params)]
         [else 0]))
     (when (positive? nparams)
       (parse-error who "entry function must have no parameters" #f))
     (declared-program entry-key entry-fn-id
                       (for/vector ([p (in-list ordered)])
                         (hash-ref declared (module-path-key p)))))))

(define (declare-rt-module module)
  (declare-rt-program (list module)))
