#lang racket/base

;; rt 表面语法 → rt core-expr（07 §3–§4、08 §2）
;;
;; v1 切片（脚手架，非最终设计）：
;;   - 单 module；不走 expander（rt 没有用户宏；`let` 等糖在这里展开）。
;;   - 模块级 `define-var` 的初值只支持字面量；模块级表达式先不做。
;;   - 错误不带 srcloc（接 reader 的 syntax 之后再补）。

(provide parse-rt-module
         parse-rt-program
         parse-provide-specs
         (all-from-out "./scope.rkt"))

(require racket/list
         racket/match
         "../common/api.rkt"
         "./model.rkt"
         "./prims.rkt"
         "./desugar.rkt"
         "./scope.rkt")

(define (errorf fmt . args) (apply error 'rt-parse fmt args))

;; ---------------------------------------------------------------------------
;; 入口

(define (parse-rt-program form)
  (match form
    [(list 'module path 'rt body ...) (parse-rt-module (path->list path) body)]
    [(list 'module _ lang _ ...) (errorf "expected (module <path> rt ...), got lang ~a" lang)]
    [_ (errorf "expected a (module <path> rt ...) form")]))

(define (path->list p)
  (cond
    [(symbol? p) (list p)]
    [(and (pair? p) (list? p) (andmap symbol? p)) p]
    [else (errorf "bad module path: ~a" p)]))

;; --- provide / 导出签名（12 §5）----------------------------------------------

;; provide spec 的 tagged union；每种只带有效字段。
(struct provide-names (pairs) #:transparent)       ; pairs : (listof (cons local export))
(struct provide-all-defined () #:transparent)
(struct provide-all-from (paths) #:transparent)
(struct provide-prefix (prefix inner) #:transparent) ; inner : (listof provide-spec)
(struct provide-except (inner names) #:transparent)  ; names : (listof symbol)

(define (parse-provide-specs specs) (map parse-provide-spec specs))

;; provide spec AST（12 §5.1）
(define (parse-provide-spec spec)
  (define (name-spec-name n)
    (cond
      [(symbol? n) n]
      [(and (pair? n) (memq (car n) '(value type macro))) (cadr n)]
      [else (errorf "bad name-spec: ~a" n)]))
  (cond
    [(symbol? spec) (provide-names (list (cons spec spec)))]
    [(pair? spec)
     (case (car spec)
       [(value)
        (match spec
          [(list 'value id) (provide-names (list (cons (name-spec-name id) id)))]
          [_ (errorf "bad (value …): ~a" spec)])]
       [(all-defined-out) (provide-all-defined)]
       [(all-from-out)
        (match spec
          [(list 'all-from-out paths ...) (provide-all-from paths)]
          [_ (errorf "bad all-from-out: ~a" spec)])]
       [(rename-out)
        (provide-names
         (for/list ([pair (in-list (cdr spec))])
           (match pair
             [(list old new) (cons (name-spec-name old) new)]
             [_ (errorf "bad rename-out pair: ~a" pair)])))]
       [(prefix-out)
        (match spec
          [(list 'prefix-out prefix sub ...)
           (unless (symbol? prefix) (errorf "prefix-out: prefix must be a symbol: ~a" prefix))
           (provide-prefix prefix (map parse-provide-spec sub))]
          [_ (errorf "bad prefix-out: ~a" spec)])]
       [(except-out)
        (match spec
          [(list 'except-out sub names ...)
           (provide-except (parse-provide-spec sub) (map name-spec-name names))]
          [_ (errorf "bad except-out: ~a" spec)])]
       [else (errorf "v1 slice: unsupported provide spec: ~a" spec)])]
    [else (errorf "bad provide spec: ~a" spec)]))

(define (build-exports path provided-specs globals funs import-origins)
  (define (symbol-name<? a b) (string<? (symbol->string a) (symbol->string b)))
  (define (all-defined-names)
    (sort (append (hash-keys globals) (hash-keys funs)) symbol-name<?))
  (define (materialize spec)
    (cond
      [(provide-names? spec) (provide-names-pairs spec)]
      [(provide-all-defined? spec)
       (for/list ([n (in-list (all-defined-names))]) (cons n n))]
      [(provide-all-from? spec)
       (define paths (provide-all-from-paths spec))
       (sort (for/list ([(n src) (in-hash import-origins)] #:when (member src paths))
               (cons n n))
             (lambda (a b) (symbol-name<? (car a) (car b))))]
      [(provide-prefix? spec)
       (define p (provide-prefix-prefix spec))
       (append* (for/list ([sub (in-list (provide-prefix-inner spec))])
                  (for/list ([pr (in-list (materialize sub))])
                    (cons (car pr) (string->symbol (format "~a~a" p (cdr pr)))))))]
      [(provide-except? spec)
       (define names (provide-except-names spec))
       (for/list ([pr (in-list (materialize (provide-except-inner spec)))]
                  #:unless (memq (car pr) names))
         pr)]
      [else (errorf "internal: bad provide spec ~a" spec)]))
  (define pairs (append* (for/list ([spec (in-list provided-specs)]) (materialize spec))))
  (define h (make-hash))
  (define by-export (make-hash))
  (for ([pr (in-list pairs)])
    (define local (car pr))
    (define export (cdr pr))
    (define g (hash-ref globals local #f))
    (define f (hash-ref funs local #f))
    (define entry (cond [g (cons 'variable g)] [f (cons 'procedure f)]
                        [else (errorf "module ~a provides an undefined name ~a" path local)]))
    (when (hash-has-key? by-export export)
      (unless (equal? (hash-ref by-export export) local)
        (errorf "module ~a exports ~a from both ~a and ~a"
                path export (hash-ref by-export export) local)))
    (hash-set! by-export export local)
    (hash-set! h export entry))
  h)

(define (parse-rt-module path body
                          #:imports [imports (hash)]
                          #:import-origins [import-origins (hash)]
                          #:provides [provides #f])
  (define sc (build-module-scope path body #:imports imports))
  (define types (module-scope-types sc))
  (define funs (module-scope-funs sc))
  (define globals (module-scope-globals sc))

  ;; provide 的 spec：显式参数优先，其次模块体里的 (provide ...) 形式。
  ;; scan 之后的 body 通常已移除协议形式；这里保留直接 parse 的兼容路径。
  (define provided
    (or provides
        (append*
         (for/list ([form body]
                    #:when (and (pair? form) (eq? (car form) 'provide)))
           (parse-provide-specs (cdr form))))))

  (define defs
    (for/list ([d (in-list (module-scope-decls sc))])
      (cond
        [(module-var-decl? d)
         (parse-global-init types funs (module-var-decl-init-form d) (module-var-decl-binding d))]
        [(module-fun-decl? d)
         (parse-fun-body types funs globals (module-fun-decl-info d) (module-fun-decl-body d))]
        [else (errorf "internal: bad module declaration")])))
  (rt-module path types (module-scope-structs sc) '()
             defs
             (build-exports path provided globals funs import-origins)))

;; ---------------------------------------------------------------------------
;; 全局变量与函数头

;; 全局初值：字面量（整数/布尔）或 (lambda-ptr f) 的 code-desc 地址。
(define (parse-global-init types funs init-form b)
  (define t (var-binding-type b))
  (define init
    (and init-form
         (cond
           [(exact-integer? init-form) (literal-expr #f init-form)]
           [(boolean? init-form) (literal-expr #f init-form)]
           [(and (pair? init-form) (eq? (car init-form) 'lambda-ptr))
            (parse-expr types funs (hash) (empty-local-scope) init-form #f)]
           [else (errorf "global initializer must be a literal or (lambda-ptr f): ~a" init-form)])))
  (define-var-expr t (var-binding-key b) init))

;; ---------------------------------------------------------------------------
;; 函数体

(define (parse-fun-body types funs globals info body)
  (define scopes (local-scope-push (empty-local-scope)))
  (for ([f (fun-info-formals info)])
    (match-define (list t k n) f)
    (local-scope-add! scopes n (var-binding k t)))
  (define exprs (parse-block types funs globals scopes body (fun-info-ret info)))
  (define-fun-expr (fun-info-ret info) (fun-info-key info) (fun-info-formals info)
                   (fun-info-ret info) (begin-expr #f exprs)))

;; ---------------------------------------------------------------------------
;; 块与语句（08 §2.1：块顶层 define-var 构成定义区）

;; let 的绑定阶段状态：名字、已绑定的 var-binding、initializer 源码。
(struct local-decl (name binding init-form) #:transparent)

(define (decl-form? f)
  (and (pair? f) (memq (car f) '(define define-var define-fun))))

;; 块顶层的表面 define 只允许归一成 define-var；函数只在模块级（08 §2.1）。
(define (block-decl-core types f)
  (define core (normalize-declaration-form
                f
                (lambda (t) (parse-type-expr types t))))
  (unless (eq? (car core) 'define-var)
    (errorf "function definitions are only allowed at module level: ~a" f))
  core)

(define (parse-block types funs globals scopes forms fun-ret)
  (define scopes* (local-scope-push scopes))
  ;; 0011 §4.3：块顶层所有定义名字先绑定（letrec），
  ;; 但 initializer / 表达式仍按源码顺序处理。
  (define decl-cores (make-hasheq))
  (define decl-bindings (make-hasheq))
  (for ([f (in-list forms)] #:when (decl-form? f))
    (define core (block-decl-core types f))
    (define b (parse-define-var types core))
    (local-scope-add! scopes* (key-name (var-binding-key b)) b)
    (hash-set! decl-cores f core)
    (hash-set! decl-bindings f b))
  (for/list ([f (in-list forms)])
    (define core (hash-ref decl-cores f #f))
    (cond
      [core
       (define b (hash-ref decl-bindings f))
       (define init-form (match core [(list _ _ i) i] [_ #f]))
       (define init (and init-form (parse-expr types funs globals scopes* init-form fun-ret)))
       (define-var-expr (var-binding-type b) (var-binding-key b) init)]
      [else (parse-expr types funs globals scopes* f fun-ret)])))

(define (env-global globals name) (hash-ref globals name #f))
(define (lookup types scopes globals name)
  (or (local-scope-lookup scopes name) (env-global globals name)))

;; ---------------------------------------------------------------------------
;; 表达式

(define (parse-expr types funs globals scopes form fun-ret)
  (cond
    [(exact-integer? form) (literal-expr #f form)]
    [(boolean? form) (literal-expr #f form)]
    [(symbol? form)
     (define b (lookup types scopes globals form))
     (unless b (errorf "unbound identifier: ~a" form))
     (var-ref-expr #f (var-binding-key b))]
    [(pair? form) (parse-pair types funs globals scopes form fun-ret)]
    [else (errorf "unsupported expression: ~a" form)]))

(define (parse-pair types funs globals scopes form fun-ret)
  (define head (car form))
  (unless (symbol? head) (errorf "v1 slice: no first-class functions: ~a" form))
  (case head
    [(if)
     (match form
       [(list 'if c t e) (if-expr #f (parse-expr types funs globals scopes c fun-ret)
                                  (parse-expr types funs globals scopes t fun-ret)
                                  (parse-expr types funs globals scopes e fun-ret))]
       [_ (errorf "if expects (if test then else); use when for a single branch: ~a" form)])]
    [(when)
     (match form
       [(list 'when c body body* ...)
        (when-expr #f (parse-expr types funs globals scopes c fun-ret)
                   (parse-block types funs globals scopes (cons body body*) fun-ret))]
       [_ (errorf "when expects (when test body ...): ~a" form)])]
    [(while)
     (match form
       [(list 'while c body ...)
        (while-expr #f (parse-expr types funs globals scopes c fun-ret)
                    (parse-block types funs globals scopes body fun-ret))]
       [_ (errorf "bad while: ~a" form)])]
    [(begin)
     (begin-expr #f (parse-block types funs globals scopes (cdr form) fun-ret))]
    [(set!)
     (match form
       [(list 'set! target rhs) (parse-assign types funs globals scopes target rhs fun-ret)]
       [_ (errorf "bad set!: ~a" form)])]
    [(return)
     (match form
       [(list 'return) (return-expr #f #f)]
       [(list 'return e) (return-expr #f (parse-expr types funs globals scopes e fun-ret))]
       [_ (errorf "bad return: ~a" form)])]
    [(lambda-ptr)
     (match form
       [(list 'lambda-ptr f)
        (unless (symbol? f) (errorf "lambda-ptr expects a function name: ~a" f))
        (define info (hash-ref funs f #f))
        (unless info (errorf "lambda-ptr expects a function name: ~a" f))
        (lambda-ptr-expr #f (fun-info-key info))]
       [_ (errorf "bad lambda-ptr: ~a" form)])]
    [(lambda-ptr-call)
     (match form
       [(list 'lambda-ptr-call fp arg ...)
        (call-ptr-expr #f (parse-expr types funs globals scopes fp fun-ret)
                       (for/list ([a (in-list arg)]) (parse-expr types funs globals scopes a fun-ret)))]
       [_ (errorf "bad lambda-ptr-call: ~a" form)])]
    [(let) (parse-let types funs globals scopes form fun-ret)]
    [(define define-var define-fun)
     (errorf "definition is only allowed at module/block top level: ~a" form)]
    [(asm) (parse-asm types funs globals scopes form fun-ret)]
    [(get-addr)
     (match form
       [(list 'get-addr e)
        (define v (parse-expr types funs globals scopes e fun-ret))
        (unless (var-ref-expr? v) (errorf "(get-addr x) needs a variable: ~a" e))
        (prim-app-expr #f 'get-addr (list v))]
       [_ (errorf "bad get-addr: ~a" form)])]
    [(field-ref field-addr)
     (match form
       [(list h base tname fld)
        (define bt (parse-type-expr types tname))
        (unless (type-struct? bt) (errorf "~a needs a struct type: ~a" h tname))
        (unless (struct-field bt fld) (errorf "no field ~a in ~a" fld tname))
        (field-ref-expr #f (parse-expr types funs globals scopes base fun-ret) bt fld
                        (eq? head 'field-addr))]
       [_ (errorf "bad ~a: ~a" head form)])]
    [(index-ref index-addr)
     (match form
       [(list h base tname idx)
        (define bt (parse-type-expr types tname))
        (unless (type-array? bt) (errorf "~a needs an array type: ~a" h tname))
        (index-ref-expr #f (parse-expr types funs globals scopes base fun-ret) bt
                        (parse-expr types funs globals scopes idx fun-ret)
                        (eq? head 'index-addr))]
       [_ (errorf "bad ~a: ~a" head form)])]
    [(sizeof alignof)
     (match form
       [(list h tname) (prim-app-expr #f h (list (parse-type-expr types tname)))]
       [_ (errorf "bad ~a: ~a" head form)])]
    [(offsetof)
     (match form
       [(list 'offsetof tname fld)
        (define bt (parse-type-expr types tname))
        (unless (type-struct? bt) (errorf "offsetof needs a struct type: ~a" tname))
        (unless (struct-field bt fld) (errorf "no field ~a in ~a" fld tname))
        (prim-app-expr #f 'offsetof (list bt fld))]
       [_ (errorf "bad offsetof: ~a" form)])]
    [(layout-addr layout-size layout-align)
     (match form
       [(list h name) (literal-expr #f (list 'layout-ref name (string->symbol (substring (symbol->string h) 6))))]
       [_ (errorf "bad ~a: ~a" head form)])]
    [(array-bytes)
     (match form
       [(list 'array-bytes tname) (prim-app-expr #f 'array-bytes (list (parse-type-expr types tname)))]
       [_ (errorf "bad array-bytes: ~a" form)])]
    [(load store)
     ;; (load τ p off) / (store τ p off v)：τ 是类型实参，不是普通表达式。
     (match form
       [(list 'load tname p off)
        (prim-app-expr #f 'load
                       (list (parse-type-expr types tname)
                             (parse-expr types funs globals scopes p fun-ret)
                             (parse-expr types funs globals scopes off fun-ret)))]
       [(list 'store tname p off v)
        (prim-app-expr #f 'store
                       (list (parse-type-expr types tname)
                             (parse-expr types funs globals scopes p fun-ret)
                             (parse-expr types funs globals scopes off fun-ret)
                             (parse-expr types funs globals scopes v fun-ret)))]
       [_ (errorf "bad ~a: ~a" head form)])]
    [(truncate zext sext bitcast)
     (match form
       [(list h tname e)
        (prim-app-expr #f h (list (parse-type-expr types tname)
                                  (parse-expr types funs globals scopes e fun-ret)))]
       [_ (errorf "bad ~a: ~a" head form)])]
    [(object-as-layout layout-as-object)
     (match form
       [(list h e tname)
        (prim-app-expr #f h (list (parse-expr types funs globals scopes e fun-ret)
                                  (parse-type-expr types tname)))]
       [_ (errorf "bad ~a: ~a" head form)])]
    [else
     (cond
       [(hash-has-key? funs head)
        (call-expr #f (fun-info-key (hash-ref funs head))
                   (for/list ([a (cdr form)]) (parse-expr types funs globals scopes a fun-ret)))]
       [(prim-name? head)
        (define ar (prim-arity head))
        (when ar
          (unless (= (length (cdr form)) (car ar))
            (errorf "~a expects ~a argument(s), got ~a" head (car ar) (length (cdr form)))))
        (prim-app-expr #f head (for/list ([a (cdr form)]) (parse-expr types funs globals scopes a fun-ret)))]
       [else (errorf "unknown function or primitive: ~a" head)])]))

(define (parse-assign types funs globals scopes target rhs fun-ret)
  (define rv (parse-expr types funs globals scopes rhs fun-ret))
  (assign-expr #f (parse-assign-target types funs globals scopes target fun-ret) rv))

;; 赋值左值：变量名 / field-ref / index-ref；类型由声明决定。
(define (parse-assign-target types funs globals scopes target fun-ret)
  (cond
    [(and (pair? target) (memq (car target) '(field-ref index-ref)))
     (parse-pair types funs globals scopes target fun-ret)]
    [(symbol? target)
     (parse-expr types funs globals scopes target fun-ret)]
    [else
     (errorf "set! target must be a variable, field-ref, or index-ref: ~a" target)]))

(define (parse-let types funs globals scopes form fun-ret)
  (match form
    [(list 'let bindings body ...)
     ;; 0011 §4.3：let 的绑定是 letrec 语义；initializer 仍按源码顺序执行。
     (define scopes* (local-scope-push scopes))
     (define decls
       (for/list ([b (in-list bindings)])
         (match b
           [(list (list tname name) init-form)
            (unless (symbol? name) (errorf "let name must be a symbol: ~a" name))
            (define t (parse-type-expr types tname))
            (define binding (var-binding (make-key name) t))
            (local-scope-add! scopes* name binding)
            (local-decl name binding init-form)]
           [_ (errorf "bad let binding: ~a" b)])))
     (define defs
       (for/list ([d (in-list decls)])
         (define b (local-decl-binding d))
         (define init (parse-expr types funs globals scopes* (local-decl-init-form d) fun-ret))
         (define-var-expr (var-binding-type b) (var-binding-key b) init)))
     (begin-expr #f (append defs (parse-block types funs globals scopes* body fun-ret)))]
    [_ (errorf "bad let: ~a" form)]))

;; ---------------------------------------------------------------------------
;; asm

;; parse 阶段的 asm bind 状态；离开 parse 时转回 BIR/vasm 现有的
;; `(vreg mode key type)` 列表契约。
(struct asm-bind-spec (vreg mode key type) #:transparent)

(define (asm-bind-spec->raw b)
  (list (asm-bind-spec-vreg b)
        (asm-bind-spec-mode b)
        (asm-bind-spec-key b)
        (asm-bind-spec-type b)))

(define (parse-asm-bind types globals scopes bind-form)
  (match bind-form
    [(list 'bind (list entries ...))
     (for/list ([e (in-list entries)])
       (match e
         ;; temp 没有 rt 绑定，类型必须显式写：(temp asm-var (τ))
         [(list 'temp v (list tname))
          (unless (symbol? v)
            (errorf "asm bind vreg must be a symbol: ~a" v))
          (asm-bind-spec v 'temp #f (parse-type-expr types tname))]
         ;; 操作在前：(in in-var asm-var) / (out out-var asm-var)
         ;; vreg 的类型从 rt 变量的声明推断。
         [(list mode var v)
          (unless (memq mode '(in out inout))
            (errorf "asm bind mode must be in/out/inout/temp: ~a" mode))
          (unless (symbol? var)
            (errorf "asm bind rt variable must be a symbol: ~a" var))
          (unless (symbol? v)
            (errorf "asm bind vreg must be a symbol: ~a" v))
          (define b (lookup types scopes globals var))
          (unless b (errorf "asm bind: unbound ~a" var))
          (asm-bind-spec v mode (var-binding-key b) (var-binding-type b))]
         [_ (errorf "bad asm bind entry: ~a" e)]))]
    [_ (errorf "bad asm bind: ~a" bind-form)]))

(define (parse-asm-effects effects-form)
  (match effects-form
    [(list 'effects es ...)
     (for ([e (in-list es)])
       (unless (memq e '(:memory-read :memory-write :memory :trap))
         (errorf "unknown asm effect: ~a" e)))
     es]
    [_ (errorf "bad asm effects: ~a" effects-form)]))

(define (parse-asm types funs globals scopes form fun-ret)
  (match form
    [(list 'asm bind-form effects-form instr ...)
     (define binds
       (map asm-bind-spec->raw (parse-asm-bind types globals scopes bind-form)))
     (define effects (parse-asm-effects effects-form))
     ;; asm 指令保持原样；不在这里为任何指令做名字解析。
     ;; asm 只补 rt 做不到的机器操作，地址/全局访问用 rt 的 get-addr / 变量。
     (asm-expr #f binds effects instr)]
    [_ (errorf "bad asm: ~a" form)]))
