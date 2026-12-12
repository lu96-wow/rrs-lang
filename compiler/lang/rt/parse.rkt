#lang racket/base
(require "../../types/api.rkt")

;; rt body parser, first slice.
;;
;; Consumes the annotated syntax stream from lang/rt/binders.rkt.  Types are
;; taken from the declaration pass; this parser builds core-expr nodes with
;; type fields left #f for the later typecheck pass.

(provide parse-rt-module)

(require racket/list
         racket/match
         "../../common/api.rkt"
         "../../frontend/api.rkt"
         "../../core/api.rkt"
         "declare.rkt"
         "names.rkt"
         "core-expr.rkt"
         "prims.rkt")

(define (errorf fmt . args) (apply error 'rt-parse fmt args))

(define (els s) (syntax-list-elements s))

(define (head-name s)
  (define e (els s))
  (and e (identifier? (car e)) (stx-e (car e))))

;; 当前正在解析的表达式来源：没有 srcloc 的宏生成节点继承父来源。
(define current-src (make-parameter #f))

(define (src-of s)
  (define loc (and (stx? s) (stx-srcloc s)))
  (cond
    [loc (direct-source loc)]
    [(current-src) (derived-source (current-src))]
    [else #f]))

(struct ctx (funs globals types
             fun-by-hname global-by-hname type-by-hname)
  #:transparent)

(define (formal-shape? f)
  (match (els f)
    [(list _ v) (identifier? v)]
    [_ #f]))

(define (resolve-var! id c)
  (define b (resolve id 0 'value (lambda (_p _s _n) #f)))
  (cond
    [(eq? b 'ambiguous)
     (errorf "ambiguous variable: ~a" (stx-e id))]
    [(and (binding? b) (var-binding? (binding-payload b)))
     (binding-payload b)]
    [(binding? b)
     (or (hash-ref (ctx-global-by-hname c) (binding-hname b) #f)
         (errorf "unbound variable binding: ~a" (stx-e id)))]
    [else
     (errorf "unbound variable: ~a" (stx-e id))]))

;; Function heads are identifiers too.  Resolve them through the same scope
;; tables as variables; never fall back to the spelling.
(define (lookup-fun id c)
  (define b (resolve id 0 'value (lambda (_p _s _n) #f)))
  (cond
    [(eq? b 'ambiguous)
     (errorf "ambiguous function: ~a" (stx-e id))]
    [(binding? b)
     (hash-ref (ctx-fun-by-hname c) (binding-hname b) #f)]
    [else #f]))

(define (parse-type* form c)
  (parse-type-expr (ctx-types c) form
                   #:funs (ctx-funs c)
                   #:type-by-hname (ctx-type-by-hname c)
                   #:fun-by-hname (ctx-fun-by-hname c)))

(define (merge-hash* a b)
  (define out (make-hash))
  (for ([(k v) (in-hash a)]) (hash-set! out k v))
  (when b (for ([(k v) (in-hash b)]) (hash-set! out k v)))
  out)

(define (parse-rt-module path decls annotated-forms
                          #:exports [exports (hash)]
                          #:fun-by-hname [extra-fun-by-hname #f]
                          #:global-by-hname [extra-global-by-hname #f]
                          #:type-by-hname [extra-type-by-hname #f])
  (define c (ctx (rt-declarations-funs decls)
                 (rt-declarations-globals decls)
                 (rt-declarations-types decls)
                 (merge-hash* (rt-declarations-fun-by-hname decls)
                              extra-fun-by-hname)
                 (merge-hash* (rt-declarations-global-by-hname decls)
                              extra-global-by-hname)
                 (merge-hash* (rt-declarations-type-by-hname decls)
                              extra-type-by-hname)))
  (define defs
    (for/list ([f (in-list annotated-forms)])
      ;; 顶层 form 也作为来源上下文，宏生成的无 srcloc 子节点可以继承。
      (parameterize ([current-src (src-of f)])
        (case (head-name f)
          [(struct layout-struct) #f]
          [(define-fun) (parse-define-fun f c)]
          [(define-var) (parse-define-var f c)]
          [(define) (parse-define f c)]
          [else
           ;; Module-level expressions are not in the first slice.
           (errorf "unsupported module-level form: ~a" (stx->datum f))]))))
  (rt-module (if (symbol? path) (list path) path)
             (rt-declarations-types decls) (rt-declarations-structs decls)
             '() (filter values defs) exports))

;; ---------------------------------------------------------------------------
;; block / expression

(define (block-define-variable? f)
  (and (eq? (head-name f) 'define)
       (let* ([e (els f)] [te (and (pair? e) (els (cadr e)))])
         (and te (= 2 (length te)) (identifier? (cadr te))))))

(define (parse-block forms c)
  (for/list ([f (in-list forms)])
    (cond
      [(eq? (head-name f) 'define-var) (parse-define-var f c)]
      [(block-define-variable? f) (parse-block-define f c)]
      [else (parse-expr f c)])))

(define (parse-block-define form c)
  (define e (els form))
  (match e
    [(list _ target init ...)
     (define te (els target))
     (match te
       [(list _ id)
        (define b (resolve-var! id c))
        (define init* (and (pair? init) (parse-expr (car init) c)))
        (define-var-expr (var-binding-type b) (var-binding-key b) init* (src-of form))]
       [_ (errorf "bad block define: ~a" (stx->datum form))])]
    [_ (errorf "bad block define: ~a" (stx->datum form))]))

(define (parse-define-var form c)
  (define e (els form))
  (match e
    [(list _ bform init ...)
     (define bparts (els bform))
     (match bparts
       [(list _ id)
        (define b (resolve-var! id c))
        (define init* (and (pair? init) (parse-expr (car init) c)))
        (define-var-expr (var-binding-type b) (var-binding-key b) init* (src-of form))]
       [_ (errorf "bad define-var: ~a" (stx->datum form))])]
    [_ (errorf "bad define-var: ~a" (stx->datum form))]))

(define (parse-define-fun form c)
  (define e (els form))
  (match e
    [(list _ name formals _ret body ...)
     (define info (or (lookup-fun name c)
                      (errorf "missing function declaration for ~a" (stx-e name))))
     (define-fun-expr #f (fun-info-key info) (fun-info-formals info)
                      (fun-info-ret info)
                      (begin-expr #f (parse-block body c) (derived-source (src-of form)))
                      (src-of form))]
    [_ (errorf "bad define-fun: ~a" (stx->datum form))]))

(define (parse-define form c)
  (define e (els form))
  (match e
    [(list _ target rest ...)
     (cond
       [(identifier? target)
        (match rest
          [(list lam)
           (define info (or (lookup-fun target c)
                            (errorf "missing function declaration for ~a" (stx-e target))))
           (define le (els lam))
           (define body (cdddr le))
           (define-fun-expr #f (fun-info-key info) (fun-info-formals info)
                            (fun-info-ret info)
                            (begin-expr #f (parse-block body c) (derived-source (src-of form)))
                            (src-of form))]
          [_ (errorf "unsupported define: ~a" (stx->datum form))])]
       [else
        (define te (els target))
        (cond
          [(and te (identifier? (car te)) (andmap formal-shape? (cdr te)) (pair? rest))
           (define name (stx-e (car te)))
           (define info (or (lookup-fun (car te) c)
                            (errorf "missing function declaration for ~a" name)))
           (define-fun-expr #f (fun-info-key info) (fun-info-formals info)
                            (fun-info-ret info)
                            (begin-expr #f (parse-block (cdr rest) c) (derived-source (src-of form)))
                            (src-of form))]
          [(and te (= 2 (length te)) (identifier? (cadr te)))
           (define name (stx-e (cadr te)))
           (define b (resolve-var! (cadr te) c))
           (define init* (and (pair? rest) (parse-expr (car rest) c)))
           (define-var-expr (var-binding-type b) (var-binding-key b) init* (src-of form))]
          [else (errorf "unsupported define: ~a" (stx->datum form))])])]
    [_ (errorf "bad define: ~a" (stx->datum form))]))

(define (parse-expr s c)
  (parameterize ([current-src (src-of s)])
    (parse-expr* s c)))

(define (parse-expr* s c)
  (cond
    [(exact-integer? (stx-e s)) (literal-expr #f (stx-e s) (src-of s))]
    [(boolean? (stx-e s)) (literal-expr #f (stx-e s) (src-of s))]
    [(symbol? (stx-e s))
     (define b (resolve-var! s c))
     (var-ref-expr (var-binding-type b) (var-binding-key b) (src-of s))]
    [(pair? (stx-e s)) (parse-pair s c)]
    [else (errorf "unsupported expression: ~a" (stx->datum s))]))

(define (parse-pair s c)
  (define head (head-name s))
  (define e (els s))
  (case head
    [(if)
     (match e
       [(list _ test then else)
        (if-expr #f (parse-expr test c) (parse-expr then c) (parse-expr else c) (src-of s))]
       [_ (errorf "bad if: ~a" (stx->datum s))])]
    [(when)
     (match e
       [(list _ test body ...)
        (when-expr #f (parse-expr test c) (parse-block body c) (src-of s))]
       [_ (errorf "bad when: ~a" (stx->datum s))])]
    [(while)
     (match e
       [(list _ test body ...)
        (while-expr #f (parse-expr test c) (parse-block body c) (src-of s))]
       [_ (errorf "bad while: ~a" (stx->datum s))])]
    [(begin)
     (begin-expr #f (parse-block (cdr e) c) (src-of s))]
    [(let)
     (match e
       [(list _ bindings body ...)
        (define bs (syntax-list-elements bindings))
        (unless bs (errorf "bad let bindings: ~a" (stx->datum s)))
        (define defs
          (for/list ([b (in-list bs)])
            (match (els b)
              [(list bform init)
               (define bparts (els bform))
               (match bparts
                 [(list _ id)
                  (define vb (resolve-var! id c))
                  (define-var-expr (var-binding-type vb) (var-binding-key vb)
                                   (parse-expr init c)
                                   (src-of b))]
                 [_ (errorf "bad let binding: ~a" (stx->datum b))])]
              [_ (errorf "bad let binding: ~a" (stx->datum b))])))
        (begin-expr #f (append defs (parse-block body c)) (src-of s))]
       [_ (errorf "bad let: ~a" (stx->datum s))])]
    [(set!)
     (match e
       [(list _ target rhs)
        (assign-expr #f (parse-assign-target target c) (parse-expr rhs c) (src-of s))]
       [_ (errorf "bad set!: ~a" (stx->datum s))])]
    [(return)
     (match e
       [(list _) (return-expr #f #f (src-of s))]
       [(list _ v) (return-expr #f (parse-expr v c) (src-of s))]
       [_ (errorf "bad return: ~a" (stx->datum s))])]
    [(lambda-ptr)
     (match e
       [(list _ f)
        (define name (stx-e f))
        (define info (lookup-fun f c))
        (unless info (errorf "lambda-ptr expects a function name: ~a" name))
        (lambda-ptr-expr
         (lambda-ptr-type (fun-info-label info))
         (fun-info-key info)
         (src-of s))]
       [_ (errorf "bad lambda-ptr: ~a" (stx->datum s))])]
    [(lambda-ptr-call)
     (match e
       [(list _ fp arg ...)
        (call-ptr-expr #f (parse-expr fp c)
                       (for/list ([a (in-list arg)]) (parse-expr a c))
                       #f
                       (src-of s))]
       [_ (errorf "bad lambda-ptr-call: ~a" (stx->datum s))])]
    [(get-addr)
     (match e
       [(list _ x)
        (define v (parse-expr x c))
        ;; 变量保留旧的 prim 路径，lower 仍按 get-addr 处理；任意 place
        ;; （字段、元素、deref）走新的 addr-of 节点，由后续 lower 实现。
        (if (var-ref-expr? v)
            (prim-app-expr #f 'get-addr (list v) (src-of s))
            (addr-of-expr #f v (src-of s)))]
       [_ (errorf "bad get-addr: ~a" (stx->datum s))])]
    [(make)
     (match e
       [(list _ tname field ...)
        (define bt (parse-type* tname c))
        (unless (type-struct? bt)
          (errorf "make needs a struct type: ~a" (stx->datum tname)))
        (define fields
          (for/list ([f (in-list field)])
            (match (els f)
              [(list fld val)
               (unless (identifier? fld)
                 (errorf "make field name must be an identifier: ~a" (stx->datum fld)))
               (cons (resolve-field-hname bt fld) (parse-expr val c))]
              [_ (errorf "make field must be (name expr): ~a" (stx->datum f))])))
        (make-expr #f bt fields (src-of s))]
       [_ (errorf "bad make: ~a" (stx->datum s))])]
    [(make-zero)
     (match e
       [(list _ tname)
        (zero-expr (parse-type* tname c) (src-of s))]
       [_ (errorf "bad make-zero: ~a" (stx->datum s))])]
    [(array-of)
     (match e
       [(list _ tname elem ...)
        (define et (parse-type* tname c))
        (define at (make-array-type et (length elem)))
        (array-of-expr at et
                       (for/list ([x (in-list elem)]) (parse-expr x c))
                       (src-of s))]
       [_ (errorf "bad array-of: ~a" (stx->datum s))])]
    [(deref)
     (match e
       [(list _ p)
        (deref-expr #f (parse-expr p c) #f (src-of s))]
       [(list _ p tname)
        (deref-expr #f (parse-expr p c) (parse-type* tname c) (src-of s))]
       [_ (errorf "bad deref: ~a" (stx->datum s))])]
    [(field-ref field-addr)
     (match e
       [(list _ base tname fld)
        (define bt (parse-type* tname c))
        (unless (type-struct? bt) (errorf "~a needs a struct type: ~a" head (stx->datum tname)))
        (unless (identifier? fld) (errorf "field name must be an identifier: ~a" (stx->datum fld)))
        (define fh (resolve-field-hname bt fld))
        (field-ref-expr #f (parse-expr base c) bt fh
                        (eq? head 'field-addr) (src-of s))]
       [(list _ base fld)
        (unless (eq? head 'field-ref)
          (errorf "~a needs an explicit struct type: ~a" head (stx->datum s)))
        (unless (identifier? fld) (errorf "field name must be an identifier: ~a" (stx->datum fld)))
        (field-ref-expr #f (parse-expr base c) #f (field-hname fld) #f (src-of s))]
       [_ (errorf "bad ~a: ~a" head (stx->datum s))])]
    [(index-ref index-addr)
     (match e
       [(list _ base tname idx)
        (define bt (parse-type* tname c))
        (unless (type-array? bt) (errorf "~a needs an array type: ~a" head (stx->datum tname)))
        (index-ref-expr #f (parse-expr base c) bt (parse-expr idx c)
                        (eq? head 'index-addr) (src-of s))]
       [(list _ base idx)
        (unless (eq? head 'index-ref)
          (errorf "~a needs an explicit array type: ~a" head (stx->datum s)))
        (index-ref-expr #f (parse-expr base c) #f (parse-expr idx c) #f (src-of s))]
       [_ (errorf "bad ~a: ~a" head (stx->datum s))])]
    [(sizeof alignof)
     (match e
       [(list _ tname)
        (prim-app-expr #f head (list (parse-type* tname c)) (src-of s))]
       [_ (errorf "bad ~a: ~a" head (stx->datum s))])]
    [(offsetof)
     (match e
       [(list _ tname fld)
        (define bt (parse-type* tname c))
        (unless (type-struct? bt) (errorf "offsetof needs a struct type: ~a" (stx->datum tname)))
        (unless (identifier? fld) (errorf "field name must be an identifier: ~a" (stx->datum fld)))
        (define fh (resolve-field-hname bt fld))
        (prim-app-expr #f 'offsetof (list bt fh) (src-of s))]
       [_ (errorf "bad offsetof: ~a" (stx->datum s))])]
    [(array-bytes)
     (match e
       [(list _ tname)
        (prim-app-expr #f 'array-bytes (list (parse-type* tname c)) (src-of s))]
       [_ (errorf "bad array-bytes: ~a" (stx->datum s))])]
    [(layout-addr layout-end layout-size layout-align)
     (match e
       [(list _ name)
        (literal-expr #f (list 'layout-ref (stx->datum name)
                               (string->symbol (substring (symbol->string head) 7)))
                      (src-of s))]
       [_ (errorf "bad ~a: ~a" head (stx->datum s))])]
    [(load store)
     (match e
       [(list _ tname p off)
        (prim-app-expr #f 'load
                       (list (parse-type* tname c)
                             (parse-expr p c) (parse-expr off c))
                       (src-of s))]
       [(list _ tname p off v)
        (prim-app-expr #f 'store
                       (list (parse-type* tname c)
                             (parse-expr p c) (parse-expr off c) (parse-expr v c))
                       (src-of s))]
       [_ (errorf "bad ~a: ~a" head (stx->datum s))])]
    [(truncate zext sext bitcast)
     (match e
       [(list _ tname x)
        (prim-app-expr #f head
                       (list (parse-type* tname c)
                             (parse-expr x c))
                       (src-of s))]
       [_ (errorf "bad ~a: ~a" head (stx->datum s))])]
    [(object-as-layout layout-as-object)
     (match e
       [(list _ x tname)
        (prim-app-expr #f head
                       (list (parse-expr x c)
                             (parse-type* tname c))
                       (src-of s))]
       [_ (errorf "bad ~a: ~a" head (stx->datum s))])]
    [(asm) (parse-asm s c)]
    [(define-var) (parse-define-var s c)]
    [(define-fun define lambda) (errorf "definition/lambda not allowed here: ~a" (stx->datum s))]
    [else
     (cond
       [(and (identifier? (car e)) (lookup-fun (car e) c))
        (define info (lookup-fun (car e) c))
        (call-expr #f (fun-info-key info)
                   (for/list ([a (in-list (cdr e))]) (parse-expr a c))
                   (src-of s))]
       [(prim-name? head)
        (define ar (prim-arity head))
        (when ar
          (unless (= (length (cdr e)) (car ar))
            (errorf "~a expects ~a argument(s), got ~a" head (car ar) (length (cdr e)))))
        (prim-app-expr #f head
                       (for/list ([a (in-list (cdr e))]) (parse-expr a c))
                       (src-of s))]
       [else (errorf "unknown function or primitive: ~a" head)])]))
;; ---------------------------------------------------------------------------
;; assignment targets

(define (parse-assign-target target c)
  (cond
    [(and (pair? (stx-e target))
          (memq (head-name target) '(field-ref index-ref deref)))
     (parse-pair target c)]
    [(symbol? (stx-e target)) (parse-expr target c)]
    [else (errorf "set! target must be a variable, field-ref, index-ref, or deref: ~a"
                  (stx->datum target))]))

;; ---------------------------------------------------------------------------
;; asm

(struct asm-bind-spec (vreg mode key type) #:transparent)

(define (asm-bind-spec->raw b)
  (list (asm-bind-spec-vreg b) (asm-bind-spec-mode b)
        (asm-bind-spec-key b) (asm-bind-spec-type b)))

;; A local asm vreg is not a link label.  Its identity is an hname generated at
;; parse time; asm-region/prepare maps it to a unique symbol at that boundary.
(define (parse-asm-bind c bind-form)
  (match (els bind-form)
    [(list _ entries)
     (define es (syntax-list-elements entries))
     (unless es (errorf "bad asm bind: ~a" (stx->datum bind-form)))
     (define vregs (make-hash))
     (define specs
       (for/list ([entry (in-list es)])
         (define ee (els entry))
         (cond
           [(and ee (eq? (stx-e (car ee)) 'temp))
            (match ee
              [(list _ v tform)
               (unless (identifier? v) (errorf "asm bind vreg must be an identifier: ~a" (stx->datum v)))
               (define vh (asm-vreg-hname v))
               (hash-set! vregs (asm-vreg-key v) vh)
               (define te (els tform))
               (match te
                 [(list tname)
                  (asm-bind-spec vh 'temp #f (parse-type* tname c))]
                 [_ (errorf "bad asm temp type: ~a" (stx->datum tform))])]
              [_ (errorf "bad asm temp bind: ~a" (stx->datum entry))])]
           [else
            (match ee
              [(list mode var v)
               (define m (stx-e mode))
               (unless (memq m '(in out inout))
                 (errorf "asm bind mode must be in/out/inout/temp: ~a" (stx->datum mode)))
               (unless (identifier? var) (errorf "asm bind rt variable must be an identifier: ~a" (stx->datum var)))
               (unless (identifier? v) (errorf "asm bind vreg must be an identifier: ~a" (stx->datum v)))
               (define vh (asm-vreg-hname v))
               (hash-set! vregs (asm-vreg-key v) vh)
               (define b (resolve-var! var c))
               (asm-bind-spec vh m (var-binding-key b) (var-binding-type b))]
              [_ (errorf "bad asm bind entry: ~a" (stx->datum entry))])])))
     (values specs vregs)]
    [_ (errorf "bad asm bind: ~a" (stx->datum bind-form))]))

(define (asm-instr-datum s vregs)
  (cond
    [(identifier? s)
     (or (hash-ref vregs (asm-vreg-key s) #f) (stx-e s))]
    [(stx? s)
     (define e (stx-e s))
     (cond
       [(pair? e)
        (cons (asm-instr-datum (car e) vregs)
              (asm-instr-datum (cdr e) vregs))]
       [(vector? e)
        (for/vector ([x (in-vector e)]) (asm-instr-datum x vregs))]
       [else e])]
    [else s]))

(define (parse-asm-effects effects-form)
  (define ee (els effects-form))
  (cond
    [(and ee (eq? (stx-e (car ee)) 'effects))
     (define es (map stx-e (cdr ee)))
     (for ([e (in-list es)])
       (unless (memq e '(:memory-read :memory-write :memory :trap
                      :csr-read :csr-write :csr))
         (errorf "unknown asm effect: ~a" e)))
     es]
    [else (errorf "bad asm effects: ~a" (stx->datum effects-form))]))

(define (parse-asm s c)
  (match (els s)
    [(list _ bind-form effects-form instr ...)
     (define-values (binds vregs) (parse-asm-bind c bind-form))
     (asm-expr #f
               (map asm-bind-spec->raw binds)
               (parse-asm-effects effects-form)
               (for/list ([i (in-list instr)])
                 (asm-instr (asm-instr-datum i vregs) (src-of i)))
               (src-of s))]
    [_ (errorf "bad asm: ~a" (stx->datum s))]))
