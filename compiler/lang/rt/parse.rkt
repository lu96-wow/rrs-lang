#lang racket/base

;; rt parser: declared-program + expanded syntax -> raw AST.
;;
;; Module interfaces/signatures/layouts come from declare.rkt.  This pass
;; assigns dense function-local ids, resolves identifiers to binding-id/local-id
;; using scope-set subset resolution, parses all core forms/places/aggregates/
;; inline asm into raw AST, and keeps field references unresolved by name.

(provide parse-rt-program
         parse-rt-program/raw
         parse-rt-module
         parse-rt-module/raw)

(require racket/list
         racket/string
         racket/vector
         "../../common/api.rkt"
         "../../common/diagnostics.rkt"
         "types.rkt"
         "declarations.rkt"
         "raw-ast.rkt"
         "declare.rkt"
         "diagnostic.rkt")

;; ---------------------------------------------------------------------------
;; parse context

(struct local-entry (id name scopes type) #:transparent)

(struct parse-ctx
  (who path module-bindings type-env locals next-local)
  #:transparent)

(define (ctx-with ctx #:locals [locals (parse-ctx-locals ctx)])
  (struct-copy parse-ctx ctx [locals locals]))

(define (fresh-local-id! ctx)
  (define b (parse-ctx-next-local ctx))
  (define id (unbox b))
  (set-box! b (add1 id))
  id)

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

(define (module-candidates ctx space)
  (for/list ([b (in-vector (parse-ctx-module-bindings ctx))]
             #:when (eq? (rt-binding-space b) space))
    (list (rt-binding-name b) (rt-binding-scopes b) b)))

(define (local-candidates ctx)
  (for/list ([e (in-list (parse-ctx-locals ctx))])
    (list (local-entry-name e) (local-entry-scopes e)
          (cons (local-entry-id e) (local-entry-type e)))))

(define (resolve-local ctx id)
  (resolve-scoped (local-candidates ctx) id))

(define (resolve-module ctx id space)
  (resolve-scoped (module-candidates ctx space) id))

(define (unpack-resolved who id status payload what)
  (case status
    [(found) payload]
    [(ambiguous)
     (parse-error who (format "ambiguous rt ~a reference: ~a" what (stx-e id)) id)]
    [else
     (parse-error who (format "unbound rt ~a: ~a" what (stx-e id)) id)]))

(define (resolve-value-binding ctx id)
  (define-values (b status) (resolve-module ctx id 'value))
  (unpack-resolved (parse-ctx-who ctx) id status b "value"))

(define (resolve-type-id ctx id)
  (define-values (b status) (resolve-module ctx id 'type))
  (define binding (unpack-resolved (parse-ctx-who ctx) id status b "type"))
  (define decl (rt-binding-decl binding))
  (unless (binding-decl-type? decl)
    (parse-error (parse-ctx-who ctx)
                 (format "not a type binding: ~a" (stx-e id)) id))
  (binding-decl-type-type-id decl))

(define (parse-type* ctx ty-stx form)
  (parse-type (parse-ctx-who ctx) ty-stx form (parse-ctx-type-env ctx)))

(define (ensure-storable-type! who ty form what)
  (unless (rt-storable-type? ty)
    (parse-error who (format "~a type cannot store a value" what) form))
  ty)

;; ---------------------------------------------------------------------------
;; primitives

(define (primitive-rule sym)
  ;; returns (cons min max) or arity-special symbol or #f
  (cond
    [(memq sym '(+ * band bor bxor - / rem = < <= > >= land lor))
     (cons 2 #f)]
    [(memq sym '(!= shl shr sar)) (cons 2 2)]
    [(memq sym '(neg bnot lnot)) (cons 1 1)]
    [(eq? sym 'ptr-null) (cons 0 0)]
    [(eq? sym 'ptr-null?) (cons 1 1)]
    [(memq sym '(ptr-add ptr-sub ptr-diff)) (cons 2 2)]
    [(memq sym '(truncate zext sext bitcast)) 'type-expr]
    [(memq sym '(sizeof alignof array-bytes)) 'type]
    [(eq? sym 'offsetof) 'offsetof]
    [(memq sym '(load store)) 'memory]
    [else #f]))

(define (parse-expr-operands who stxs ctx)
  (for/vector ([s (in-list stxs)])
    (raw-expr-operand (parse-expr who s ctx))))

(define (parse-prim who form ctx sym)
  (define els (stx-elems who form))
  (define args (cdr els))
  (define rule (primitive-rule sym))
  (case rule
    [(type-expr)
     (unless (= (length args) 2)
       (parse-error who (format "~a expects a type and an expression" sym) form))
     (raw-prim sym
               (vector (raw-type-operand (parse-type* ctx (car args) form))
                       (raw-expr-operand (parse-expr who (cadr args) ctx)))
               (stx-srcloc form))]
    [(type)
     (unless (= (length args) 1)
       (parse-error who (format "~a expects one type argument" sym) form))
     (raw-prim sym
               (vector (raw-type-operand (parse-type* ctx (car args) form)))
               (stx-srcloc form))]
    [(offsetof)
     (unless (= (length args) 2)
       (parse-error who "offsetof expects a struct type and field" form))
     (define owner-ty (parse-type* ctx (car args) form))
     (define f-stx (cadr args))
     (unless (identifier? f-stx)
       (parse-error who "offsetof field must be an identifier" f-stx))
     (raw-prim sym
               (vector (raw-field-operand owner-ty (stx-e f-stx)))
               (stx-srcloc form))]
    [(memory)
     (define want (if (eq? sym 'load) 3 4))
     (unless (= (length args) want)
       (parse-error who (format "~a expects ~a arguments" sym want) form))
     (define ty (parse-type* ctx (car args) form))
     (raw-prim sym
               (if (eq? sym 'store)
                   (vector (raw-type-operand ty)
                           (raw-expr-operand (parse-expr who (cadr args) ctx))
                           (raw-expr-operand (parse-expr who (caddr args) ctx))
                           (raw-expr-operand (parse-expr who (cadddr args) ctx)))
                   (vector (raw-type-operand ty)
                           (raw-expr-operand (parse-expr who (cadr args) ctx))
                           (raw-expr-operand (parse-expr who (caddr args) ctx))))
               (stx-srcloc form))]
    [else
     (define n (length args))
     (define lo (car rule))
     (define hi (cdr rule))
     (unless (and (>= n lo) (or (not hi) (<= n hi)))
       (parse-error who (format "~a got ~a arguments" sym n) form))
     (raw-prim sym (parse-expr-operands who args ctx) (stx-srcloc form))]))

;; ---------------------------------------------------------------------------
;; places

(define (parse-place who stx ctx)
  (define loc (stx-srcloc stx))
  (cond
    [(identifier? stx)
     (define-values (le lstatus) (resolve-local ctx stx))
     (cond
       [(eq? lstatus 'found)
        (define id (car le))
        (raw-place-var id (stx-e stx) loc)]
       [(eq? lstatus 'ambiguous)
        (parse-error who (format "ambiguous variable: ~a" (stx-e stx)) stx)]
       [else
        (define b (resolve-value-binding ctx stx))
        (define decl (rt-binding-decl b))
        (cond
          [(binding-decl-global? decl)
           (raw-place-var (rt-binding-id b) (stx-e stx) loc)]
          [else
           (parse-error who (format "not a storage place: ~a" (stx-e stx)) stx)])])]
    [(syntax-pair? stx)
     (define els (stx-elems who stx))
     (define head (and (pair? els) (identifier? (car els)) (stx-e (car els))))
     (case head
       [(field-ref)
        (unless (= (length els) 3)
          (parse-error who "field-ref expects a place and a field name" stx))
        (define base (parse-place who (cadr els) ctx))
        (define f-stx (caddr els))
        (unless (identifier? f-stx)
          (parse-error who "field name must be an identifier" f-stx))
        (raw-place-field base (stx-e f-stx) loc)]
       [(index-ref)
        (unless (= (length els) 3)
          (parse-error who "index-ref expects a place and an index" stx))
        (raw-place-index (parse-place who (cadr els) ctx)
                         (parse-expr who (caddr els) ctx)
                         loc)]
       [(deref)
        (cond
          [(= (length els) 2)
           (raw-place-deref (parse-expr who (cadr els) ctx) #f #f loc)]
          [(= (length els) 4)
           (define raw-stx (cadr els))
           (unless (and (identifier? raw-stx) (eq? (stx-e raw-stx) 'raw))
             (parse-error who "deref form must be (deref p) or (deref raw type p)" stx))
           (define ty (ensure-storable-type!
                       who (parse-type* ctx (caddr els) stx) (caddr els)
                       "deref raw place"))
           (raw-place-deref (parse-expr who (cadddr els) ctx) ty #t loc)]
          [else
           (parse-error who "deref form must be (deref p) or (deref raw type p)" stx)])]
       [else (parse-error who "expected a place expression" stx)])]
    [else (parse-error who "expected a place expression" stx)]))

;; ---------------------------------------------------------------------------
;; blocks and expressions

(define (block-define? stx)
  (and (syntax-pair? stx) (eq? (head-sym stx) 'define)))

(define (parse-block who stxs ctx loc)
  ;; Prebind all direct block define-var names (letrec scope).
  (define defs '())
  (define seen (make-hash))
  (for ([item (in-list stxs)] #:when (block-define? item))
    (define els (stx-elems who item))
    (unless (memq (length els) '(2 3))
      (parse-error who "block define must be (define (type name) [init])" item))
    (define head (cadr els))
    (unless (syntax-list? head)
      (parse-error who "block define header must be (type name)" head))
    (define hels (stx-elems who head))
    (unless (and (= (length hels) 2) (identifier? (cadr hels)))
      (parse-error who "block define must be (define (type name) [init]); block functions are not allowed"
                   item))
    (define ty (ensure-storable-type!
                who (parse-type* ctx (car hels) item) (car hels)
                "block define"))
    (define name-stx (cadr hels))
    (ensure-bindable-name! who name-stx)
    (define name (stx-e name-stx))
    (define key (cons name (scope-set-ids (stx-scopes name-stx))))
    (when (hash-has-key? seen key)
      (parse-error who (format "duplicate block define: ~a" name) name-stx))
    (hash-set! seen key #t)
    (define id (fresh-local-id! ctx))
    (set! defs
          (append defs
                  (list (list id name (stx-scopes name-stx) ty
                              (and (= (length els) 3) (caddr els))
                              (stx-srcloc item) item)))))
  (define new-locals
    (append (parse-ctx-locals ctx)
            (for/list ([d (in-list defs)])
              (local-entry (car d) (cadr d) (caddr d) (cadddr d)))))
  (define ctx* (ctx-with ctx #:locals new-locals))
  (define exprs
    (for/vector ([item (in-list stxs)])
      (cond
        [(block-define? item)
         (define item-els (stx-elems who item))
         (define head-els (stx-elems who (cadr item-els)))
         (define name-stx (cadr head-els))
         (define name (stx-e name-stx))
         (define entry
           (for/first ([x (in-list defs)]
                       #:when (and (eq? (cadr x) name)
                                   (scope-set=? (caddr x) (stx-scopes name-stx))))
             x))
         (define init-stx (and (= (length item-els) 3) (caddr item-els)))
         (define init (and init-stx (parse-expr who init-stx ctx*)))
         (raw-define-var (car entry) name (cadddr entry) init (stx-srcloc item))]
        [else (parse-expr who item ctx*)])))
  (raw-block exprs loc))

(define (parse-let who form ctx)
  (define els (stx-elems who form))
  (unless (>= (length els) 2)
    (parse-error who "malformed let" form))
  (define bindings-stx (cadr els))
  (define body-stxs (cddr els))
  (unless (pair? body-stxs)
    (parse-error who "let body must be non-empty" form))
  (define bindings (stx-elems who bindings-stx))
  (define locals (parse-ctx-locals ctx))
  (define seen (make-hash))
  (define parsed-rev '())
  (for ([b (in-list bindings)])
    (define bels (stx-elems who b))
    (unless (= (length bels) 2)
      (parse-error who "let binding must be ((type name) init)" b))
    (define lhs (stx-elems who (car bels)))
    (unless (= (length lhs) 2)
      (parse-error who "let binding must be ((type name) init)" b))
    (define ty (ensure-storable-type!
                who (parse-type* ctx (car lhs) b) (car lhs)
                "let binding"))
    (define name-stx (cadr lhs))
    (unless (identifier? name-stx)
      (parse-error who "let binding name must be an identifier" name-stx))
    (ensure-bindable-name! who name-stx)
    (define name (stx-e name-stx))
    (define key (cons name (scope-set-ids (stx-scopes name-stx))))
    (when (hash-has-key? seen key)
      (parse-error who (format "duplicate let binding: ~a" name) name-stx))
    (hash-set! seen key #t)
    (define ctx-before (ctx-with ctx #:locals locals))
    (define init (parse-expr who (cadr bels) ctx-before))
    (define id (fresh-local-id! ctx))
    (set! locals (append locals (list (local-entry id name (stx-scopes name-stx) ty))))
    (set! parsed-rev (cons (raw-let-binding id name ty init (stx-srcloc b))
                           parsed-rev)))
  (define ctx-body (ctx-with ctx #:locals locals))
  (define body (parse-block who body-stxs ctx-body (stx-srcloc form)))
  (raw-let (list->vector (reverse parsed-rev)) body (stx-srcloc form)))

(define (parse-asm who form ctx)
  (define els (stx-elems who form))
  (define bindings '())
  (define fixed-regs '())
  (define effects '())
  (define instrs '())
  (define seen-asm-names (make-hash))
  (define (check-asm-name! nm-stx)
    (unless (identifier? nm-stx)
      (parse-error who "asm name must be an identifier" nm-stx))
    (define nm (stx-e nm-stx))
    (when (hash-has-key? seen-asm-names nm)
      (parse-error who (format "duplicate asm name: ~a" nm) nm-stx))
    (hash-set! seen-asm-names nm #t)
    nm)
  (define (resolve-asm-var var-stx)
    (define-values (le lstatus) (resolve-local ctx var-stx))
    (cond
      [(eq? lstatus 'found)
       (define id (car le))
       (values id (stx-e var-stx) (cdr le))]
      [(eq? lstatus 'ambiguous)
       (parse-error who (format "ambiguous asm variable: ~a" (stx-e var-stx)) var-stx)]
      [else
       (define b (resolve-value-binding ctx var-stx))
       (define decl (rt-binding-decl b))
       (unless (binding-decl-global? decl)
         (parse-error who (format "asm binding must be a variable: ~a" (stx-e var-stx))
                      var-stx))
       (values (rt-binding-id b) (rt-binding-name b)
               (binding-decl-global-type decl))]))
  (for ([clause (in-list (cdr els))])
    (define cels (stx-elems who clause))
    (case (head-sym clause)
      [(bind)
       (unless (= (length cels) 2)
         (parse-error who "bind clause must be (bind (entry ...))" clause))
       (define bind-entries (stx-elems who (cadr cels)))
       (for ([entry (in-list bind-entries)])
         (define eels (stx-elems who entry))
         (case (head-sym entry)
           [(in out inout)
            (unless (= (length eels) 3)
              (parse-error who "asm binding must be (in|out|inout var asm-name)" entry))
            (define var-stx (cadr eels))
            (unless (identifier? var-stx)
              (parse-error who "asm binding variable must be an identifier" var-stx))
            (define-values (ref name ty) (resolve-asm-var var-stx))
            (define asm-name (check-asm-name! (caddr eels)))
            (define loc (stx-srcloc entry))
            (set! bindings
                  (append bindings
                          (list (case (head-sym entry)
                                  [(in) (raw-asm-in ref name ty asm-name loc)]
                                  [(out) (raw-asm-out ref name ty asm-name loc)]
                                  [(inout) (raw-asm-inout ref name ty asm-name loc)]))))]
           [(temp)
            (unless (= (length eels) 3)
              (parse-error who "asm temp must be (temp asm-name (type))" entry))
            (define asm-name (check-asm-name! (cadr eels)))
            (define ty-list (stx-elems who (caddr eels)))
            (unless (= (length ty-list) 1)
              (parse-error who "asm temp type wrapper must be (type)" (caddr eels)))
            (define ty (parse-type* ctx (car ty-list) entry))
            (set! bindings
                  (append bindings
                          (list (raw-asm-temp asm-name ty asm-name (stx-srcloc entry)))))]
           [else (parse-error who "unknown asm binding kind" entry)]))]
      [(effects)
       (for ([tok (in-list (cdr cels))])
         (unless (identifier? tok)
           (parse-error who "asm effect token must be a keyword" tok))
         (define s (stx-e tok))
         (unless (memq s '(:memory-read :memory-write :memory :trap
                           :csr-read :csr-write :csr))
           (parse-error who (format "unknown asm effect: ~a" s) tok))
         (set! effects (append effects (list s))))]
      [(fixed-reg)
       (unless (= (length cels) 3)
         (parse-error who "fixed-reg must be (fixed-reg asm-name preg)" clause))
       (define nm-stx (cadr cels))
       (define preg-stx (caddr cels))
       (unless (identifier? nm-stx)
         (parse-error who "fixed-reg asm-name must be an identifier" nm-stx))
       (unless (identifier? preg-stx)
         (parse-error who "fixed-reg preg must be a register name" preg-stx))
       (set! fixed-regs
             (append fixed-regs
                     (list (raw-asm-fixed-reg (stx-e nm-stx) (stx-e preg-stx)
                                              (stx-srcloc clause)))))]
      [else
       (define op (head-sym clause))
       (unless op
         (parse-error who "asm instruction must start with an opcode" clause))
       (set! instrs
             (append instrs
                     (list (raw-asm-instr op
                                          (list->vector (map stx->datum (cdr cels)))
                                          (stx-srcloc clause))))) ]))
  (raw-asm (list->vector bindings) (list->vector fixed-regs)
           effects (list->vector instrs) (stx-srcloc form)))

(define (parse-expr who stx ctx)
  (define loc (stx-srcloc stx))
  (cond
    [(exact-integer? (stx-e stx)) (raw-int (stx-e stx) loc)]
    [(boolean? (stx-e stx)) (raw-bool (stx-e stx) loc)]
    [(string? (stx-e stx))
     (parse-error who "string literals are not part of rt core" stx)]
    [(vector? (stx-e stx))
     (parse-error who "vector literals are not part of rt core" stx)]
    [(identifier? stx)
     (define-values (le lstatus) (resolve-local ctx stx))
     (cond
       [(eq? lstatus 'found)
        (raw-var (car le) (stx-e stx) loc)]
       [(eq? lstatus 'ambiguous)
        (parse-error who (format "ambiguous variable: ~a" (stx-e stx)) stx)]
       [else
        (define b (resolve-value-binding ctx stx))
        (define decl (rt-binding-decl b))
        (cond
          [(binding-decl-global? decl)
           (raw-var (rt-binding-id b) (stx-e stx) loc)]
          [(binding-decl-function? decl)
           (parse-error who
                        (format "function is not a first-class value: ~a (use lambda-ptr-ref)"
                                (stx-e stx))
                        stx)]
          [else (parse-error who "not a value binding" stx)])])]
    [(syntax-pair? stx)
     (define els (stx-elems who stx))
     (unless (pair? els) (parse-error who "empty application" stx))
     (define head-stx (car els))
     (define head (and (identifier? head-stx) (stx-e head-stx)))
     (cond
       [(and head
             (case head
               [(return begin if when while let set! make make-zero array-of
                 load store asm lambda-ptr-ref lambda-ptr-call addr-of field-ref
                 index-ref deref) #t]
               [else #f]))
        (case head
          [(return)
           (define args (cdr els))
           (cond
             [(null? args) (raw-return #f loc)]
             [(= (length args) 1) (raw-return (parse-expr who (car args) ctx) loc)]
             [else (parse-error who "malformed return" stx)])]
          [(begin)
           (parse-block who (cdr els) ctx loc)]
          [(if)
           (unless (= (length els) 4)
             (parse-error who "if requires test, then, else" stx))
           (raw-if (parse-expr who (cadr els) ctx)
                   (parse-expr who (caddr els) ctx)
                   (parse-expr who (cadddr els) ctx) loc)]
          [(when while)
           (unless (>= (length els) 2)
             (parse-error who (format "~a requires a test" head) stx))
           (define test (parse-expr who (cadr els) ctx))
           (define body (parse-block who (cddr els) ctx loc))
           (if (eq? head 'when)
               (raw-when test body loc)
               (raw-while test body loc))]
          [(let) (parse-let who stx ctx)]
          [(set!)
           (unless (= (length els) 3)
             (parse-error who "set! requires a place and value" stx))
           (raw-set (parse-place who (cadr els) ctx)
                    (parse-expr who (caddr els) ctx) loc)]
          [(addr-of)
           (unless (= (length els) 2)
             (parse-error who "addr-of expects one place" stx))
           (raw-addr-of (parse-place who (cadr els) ctx) loc)]
          [(field-ref index-ref deref)
           (raw-read (parse-place who stx ctx) loc)]
          [(make)
           (unless (>= (length els) 2)
             (parse-error who "make requires a struct name" stx))
           (define s-stx (cadr els))
           (unless (identifier? s-stx)
             (parse-error who "make struct name must be an identifier" s-stx))
           (define tid (resolve-type-id ctx s-stx))
           (define fields
             (for/vector ([f (in-list (cddr els))])
               (define fels (stx-elems who f))
               (unless (and (= (length fels) 2) (identifier? (car fels)))
                 (parse-error who "make field must be (field expr)" f))
               (raw-field-init (stx-e (car fels))
                               (parse-expr who (cadr fels) ctx)
                               (stx-srcloc f))))
           (raw-make tid fields loc)]
          [(make-zero)
           (unless (= (length els) 2)
             (parse-error who "make-zero expects one type" stx))
           (raw-zero (parse-type* ctx (cadr els) stx) loc)]
          [(array-of)
           (unless (>= (length els) 2)
             (parse-error who "array-of requires an element type" stx))
           (when (null? (cddr els))
             (parse-error who "array-of requires at least one element" stx))
           (define ety (ensure-storable-type!
                        who (parse-type* ctx (cadr els) stx) (cadr els)
                        "array-of element"))
           (define elems (for/vector ([e (in-list (cddr els))])
                           (parse-expr who e ctx)))
           (raw-array-of ety elems loc)]
          [(load store) (parse-prim who stx ctx head)]
          [(asm) (parse-asm who stx ctx)]
          [(lambda-ptr-ref)
           (unless (and (= (length els) 2) (identifier? (cadr els)))
             (parse-error who "lambda-ptr-ref expects a function name" stx))
           (define b (resolve-value-binding ctx (cadr els)))
           (unless (binding-decl-function? (rt-binding-decl b))
             (parse-error who "lambda-ptr-ref target must be a function" stx))
           (raw-lambda-ptr-ref (rt-binding-id b) loc)]
          [(lambda-ptr-call)
           (when (null? (cdr els))
             (parse-error who "lambda-ptr-call requires a target" stx))
           (define target (parse-expr who (cadr els) ctx))
           (define args (for/vector ([a (in-list (cddr els))])
                          (parse-expr who a ctx)))
           (raw-call-ptr target args loc)])]
       [(and head (primitive-rule head))
        (parse-prim who stx ctx head)]
       [(and head (memq head '(quote quasiquote unquote unquote-splicing)))
        (parse-error who (format "quote syntax is not supported in rt: ~a" head) stx)]
       [(and head (memq head '(#%utf8 #%string #%bytes #%vector)))
        (parse-error who (format "unsupported rt literal form: ~a" head) stx)]
       [else
        ;; direct static call
        (unless (identifier? head-stx)
          (parse-error who "call target must be a static function identifier" stx))
        (define-values (le lstatus) (resolve-local ctx head-stx))
        (when (eq? lstatus 'found)
          (parse-error who (format "local variable is not callable: ~a" head) head-stx))
        (when (eq? lstatus 'ambiguous)
          (parse-error who (format "ambiguous call target: ~a" head) head-stx))
        (define b (resolve-value-binding ctx head-stx))
        (define decl (rt-binding-decl b))
        (unless (binding-decl-function? decl)
          (parse-error who (format "call target is not a function: ~a" head) stx))
        (define params (binding-decl-function-params decl))
        (define args (cdr els))
        (unless (= (length args) (vector-length params))
          (parse-error who
                       (format "function ~a expects ~a arguments, got ~a"
                               head (vector-length params) (length args))
                       stx))
        (raw-call (rt-binding-id b)
                  (for/vector ([a (in-list args)])
                    (parse-expr who a ctx))
                  (binding-decl-function-ret decl)
                  loc)])]
    [else
     (parse-error who (format "unsupported rt expression: ~s" (stx->datum stx)) stx)]))

;; ---------------------------------------------------------------------------
;; declared program -> raw program

(define (declared-type-env dm)
  (define h (make-hash))
  (for ([b (in-vector (declared-module-bindings dm))]
        #:when (eq? (rt-binding-space b) 'type))
    (define decl (rt-binding-decl b))
    (when (binding-decl-type? decl)
      (hash-set! h (rt-binding-name b) (binding-decl-type-type-id decl))))
  (for ([(name tid) (in-hash (declared-module-types dm))])
    (hash-set! h name tid))
  h)

(define (parse-declared-program dp)
  (define who 'rt-parse)
  (define modules (declared-program-modules dp))
  (define raw-modules
    (for/vector ([dm (in-vector modules)])
      (define path (declared-module-path dm))
      (define module-bindings (declared-module-bindings dm))
      (define tenv (declared-type-env dm))
      (define (base-ctx loc)
        (parse-ctx who path module-bindings tenv '() (box 0)))
      (define raw-globals
        (for/vector ([g (in-vector (declared-module-globals dm))])
          (define init-stx (global-decl-init-stx g))
          (define ctx (base-ctx (global-decl-loc g)))
          (define init
            (and init-stx (parse-expr who init-stx ctx)))
          (raw-global (global-decl-id g)
                      (global-decl-source-name g)
                      (global-decl-binding-id g)
                      (global-decl-type g)
                      init
                      (global-decl-init-kind g)
                      (global-decl-loc g))))
      (define raw-functions
        (for/vector ([f (in-vector (declared-module-functions dm))])
          (define params (function-decl-params f))
          (define n (vector-length params))
          (define next (box 0))
          (define raw-params
            (for/vector ([p (in-vector params)])
              (define id (unbox next))
              (set-box! next (add1 id))
              (raw-param (param-decl-index p) id (param-decl-name p)
                         (param-decl-type p) (param-decl-loc p))))
          (define locals
            (for/list ([p (in-vector raw-params)] [pd (in-vector params)])
              (local-entry (raw-param-id p) (raw-param-name p)
                           (param-decl-scopes pd) (raw-param-type p))))
          (define ctx
            (parse-ctx who path module-bindings tenv locals next))
          (define body-stxs (vector->list (function-decl-body-stx f)))
          (define body (parse-block who body-stxs ctx (function-decl-loc f)))
          (raw-function (function-decl-id f)
                        (function-decl-source-name f)
                        (function-decl-binding-id f)
                        raw-params
                        (function-decl-ret f)
                        body
                        (function-decl-loc f))))
      (define exports
        (for/vector ([e (in-vector (declared-module-exports dm))])
          (define b (module-export-binding e))
          (raw-module-export (module-export-name e)
                             (rt-binding-id b)
                             (case (module-export-space e)
                               [(value)
                                (if (binding-decl-function? (rt-binding-decl b))
                                    'function 'global)]
                               [(type) 'type]
                               [else (module-export-space e)]))))
      (raw-module path
                  (declared-module-init-label dm)
                  raw-globals
                  raw-functions
                  exports
                  (declared-module-dependencies dm))))
  (raw-program (declared-program-entry-module dp)
               (declared-program-entry-function dp)
               raw-modules))

(define (parse-rt-program/raw declared)
  (run-rt-pass (lambda () (parse-declared-program declared))))

(define (parse-rt-program declared)
  (define-values (raw diags) (parse-rt-program/raw declared))
  (when (pair? diags) (raise-diagnostics! diags))
  raw)

(define (parse-rt-module/raw module)
  (define-values (declared ddiags) (declare-rt-module module))
  (if (not declared)
      (values #f ddiags)
      (let-values ([(raw pdiags) (parse-rt-program/raw declared)])
        (values raw (append ddiags pdiags)))))

(define (parse-rt-module module)
  (define-values (raw diags) (parse-rt-module/raw module))
  (when (pair? diags) (raise-diagnostics! diags))
  raw)
