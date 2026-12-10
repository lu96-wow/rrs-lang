#lang racket/base

;; rt 表面语法 → rt core-expr（07 §3–§4、08 §2）
;;
;; v1 切片（脚手架，非最终设计）：
;;   - 单 module；不走 expander（rt 没有用户宏；`let` 等糖在这里展开）。
;;   - 模块级 `define-var` 的初值只支持字面量；模块级表达式先不做。
;;   - 错误不带 srcloc（接 reader 的 syntax 之后再补）。

(provide parse-rt-module
         parse-rt-program
         parse-type-expr
         (struct-out fun-info)
         (struct-out var-binding))

(require racket/list
         racket/match
         "../common/api.rkt"
         "./model.rkt"
         "./prims.rkt")

;; ---------------------------------------------------------------------------
;; 绑定 / 错误

(struct var-binding (key type) #:transparent)
(struct fun-info (key formals ret) #:transparent)   ; formals : (list (type key name))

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

(define (parse-provide-specs specs) (map parse-provide-spec specs))

;; provide spec AST（12 §5.1）
(define (parse-provide-spec spec)
  (define (name-spec-name n)
    (cond
      [(symbol? n) n]
      [(and (pair? n) (memq (car n) '(value type macro))) (cadr n)]
      [else (errorf "bad name-spec: ~a" n)]))
  (cond
    [(symbol? spec) (list 'names (list (cons spec spec)))]
    [(pair? spec)
     (case (car spec)
       [(value)
        (match spec
          [(list 'value id) (list 'names (list (cons (name-spec-name id) id)))]
          [_ (errorf "bad (value …): ~a" spec)])]
       [(all-defined-out) (list 'all-defined)]
       [(all-from-out)
        (match spec
          [(list 'all-from-out paths ...) (list 'all-from (map (lambda (p) p) paths))]
          [_ (errorf "bad all-from-out: ~a" spec)])]
       [(rename-out)
        (list 'names
              (for/list ([pair (cdr spec)])
                (match pair
                  [(list old new) (cons (name-spec-name old) new)]
                  [_ (errorf "bad rename-out pair: ~a" pair)])))]
       [(prefix-out)
        (match spec
          [(list 'prefix-out prefix sub ...)
           (unless (symbol? prefix) (errorf "prefix-out: prefix must be a symbol: ~a" prefix))
           (list 'prefix prefix (map parse-provide-spec sub))]
          [_ (errorf "bad prefix-out: ~a" spec)])]
       [(except-out)
        (match spec
          [(list 'except-out sub names ...)
           (list 'except (parse-provide-spec sub) (map name-spec-name names))]
          [_ (errorf "bad except-out: ~a" spec)])]
       [else (errorf "v1 slice: unsupported provide spec: ~a" spec)])]
    [else (errorf "bad provide spec: ~a" spec)]))

(define (build-exports path provided-specs globals funs import-origins)
  (define (all-defined-names)
    (append (hash-keys globals) (hash-keys funs)))
  (define (materialize spec)
    (case (car spec)
      [(all-defined)
       (for/list ([n (in-list (all-defined-names))]) (cons n n))]
      [(names) (cadr spec)]
      [(all-from)
       (define paths (cadr spec))
       (for/list ([(n src) (in-hash import-origins)] #:when (memq src paths))
         (cons n n))]
      [(prefix)
       (define p (cadr spec))
       (append* (for/list ([sub (in-list (caddr spec))])
                  (for/list ([pr (in-list (materialize sub))])
                    (cons (car pr) (string->symbol (format "~a~a" p (cdr pr)))))))]
      [(except)
       (define names (caddr spec))
       (for/list ([pr (in-list (materialize (cadr spec)))]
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
  (define types (make-type-env))
  (define funs (make-hash))
  (define globals (make-hash))
  (define structs '())
  (define global-bindings (box '()))    ; (listof (cons form binding))，源码序

  ;; 导入名先占位：引用解析到提供者的 key（别名，不复制 code/槽）
  (for ([(name entry) (in-hash imports)])
    (case (car entry)
      [(variable) (hash-set! globals name (cdr entry))]
      [(procedure) (hash-set! funs name (cdr entry))]
      [else (errorf "bad import entry for ~a" name)]))

  ;; provide 的 spec：显式参数优先，其次模块体里的 (provide ...) 形式
  (define provided
    (or provides
        (append*
         (for/list ([form body]
                    #:when (and (pair? form) (eq? (car form) 'provide)))
           (parse-provide-specs (cdr form))))))

  ;; 第一遍：按序登记 struct 类型 / 函数头 / 全局变量
  (for ([form body])
    (define head (and (pair? form) (car form)))
    (cond
      [(memq head '(struct layout-struct))
       (set! structs (append structs (list (parse-struct-decl types form))))]
      [(eq? head 'define-fun) (register-define-fun! types funs globals form)]
      [(eq? head 'define) (register-define-form! types funs globals form)]
      [(eq? head 'define-var)
       (register-global! types globals global-bindings form)]
      [(and (symbol? head) (type-env-has? types head)
            (pair? (cdr form)) (symbol? (cadr form)) (<= (length form) 3))
       (register-global! types globals global-bindings form)]
      [(memq head '(provide require layout-bind override)) (void)]
      [else (errorf "v1 slice: unsupported module-level form: ~a" form)]))

  ;; 第二遍：全局初值 + 函数体
  (define global-defs
    (for/list ([gb (in-list (unbox global-bindings))])
      (parse-global-init types (car gb) (cdr gb))))
  (define fun-defs
    (filter values
            (for/list ([form body])
              (define head (and (pair? form) (car form)))
              (cond
                [(eq? head 'define-fun) (parse-define-fun-body types funs globals form)]
                [(eq? head 'define) (parse-define-form-body types funs globals form)]
                [else #f]))))
  (rt-module path types structs '()
             (append global-defs fun-defs)
             (build-exports path provided globals funs import-origins)))

;; ---------------------------------------------------------------------------
;; struct / layout-struct（07 §4.1）

(define (parse-struct-decl types form)
  (match form
    [(list 'struct name fields)
     (unless (symbol? name) (errorf "struct name must be a symbol: ~a" name))
     (when (type-env-has? types name) (errorf "duplicate type ~a" name))
     (define parsed
       (for/list ([f fields])
         (match f
           [(list fname ftype)
            (unless (symbol? fname) (errorf "field name must be a symbol: ~a" fname))
            (list fname (parse-type-expr types ftype))]
           [_ (errorf "struct field must be (name type): ~a" f)])))
     (define t (auto-layout-struct name parsed))
     (type-env-add! types name t)
     t]
    [(list 'layout-struct name opts ...)
     (unless (symbol? name) (errorf "struct name must be a symbol: ~a" name))
     (when (type-env-has? types name) (errorf "duplicate type ~a" name))
     (define size-opt (findf (lambda (o) (and (pair? o) (eq? (car o) 'size))) opts))
     (define align-opt (findf (lambda (o) (and (pair? o) (eq? (car o) 'align))) opts))
     (define fields-form
       (findf (lambda (o) (and (list? o) (or (null? o) (list? (car o)))))
              (filter (lambda (o) (not (and (pair? o) (memq (car o) '(size align))))) opts)))
     (unless (and size-opt align-opt fields-form)
       (errorf "layout-struct needs (size n) (align n) and a field list: ~a" form))
     (define size (cadr size-opt))
     (define align (cadr align-opt))
     (define parsed
       (for/list ([f fields-form])
         (match f
           [(list fname ftype off)
            (list fname (parse-type-expr types ftype) off)]
           [_ (errorf "layout-struct field must be (name type offset): ~a" f)])))
     (check-explicit-layout! name size align parsed)
     (define t (type (make-label-chain (list 'path name)) 'struct size align 'raw
                     (list 'struct parsed)))
     (type-env-add! types name t)
     t]
    [_ (errorf "bad struct form: ~a" form)]))

(define (auto-layout-struct name fields)     ; fields : (list (name type))
  (define-values (out _cur _align)
    (for/fold ([out '()] [cur 0] [align 1]) ([f fields])
      (match-define (list fname ft) f)
      (define a (max 1 (type-align ft)))
      (define off (align-up cur a))
      (values (append out (list (list fname ft off))) (+ off (type-size ft)) (max align a))))
  (make-struct-type name out))

(define (check-explicit-layout! name size align fields)
  (define natural-align (apply max 1 (map (lambda (f) (type-align (cadr f))) fields)))
  (when (< align natural-align)
    (errorf "layout-struct ~a: align ~a < natural align ~a" name align natural-align))
  (when (not (exact-positive-integer? size))
    (errorf "layout-struct ~a: size must be a positive integer" name))
  (define end 0)
  (for ([f fields])
    (match-define (list fname ft off) f)
    (define a (max 1 (type-align ft)))
    (unless (zero? (modulo off a))
      (errorf "layout-struct ~a: field ~a offset ~a not aligned to ~a" name fname off a))
    (when (< off end)
      (errorf "layout-struct ~a: field ~a overlaps previous field" name fname))
    (set! end (+ off (type-size ft))))
  (when (> end size)
    (errorf "layout-struct ~a: fields need ~a bytes > declared size ~a" name end size)))

;; ---------------------------------------------------------------------------
;; 类型表达式

(define (parse-type-expr types form)
  (cond
    [(symbol? form)
     (or (type-env-lookup types form) (errorf "unknown type: ~a" form))]
    [(and (pair? form) (eq? (car form) 'struct))
     (match form
       [(list 'struct name)
        (or (type-env-lookup types name) (errorf "unknown struct type: ~a" name))]
       [_ (errorf "bad struct type: ~a" form)])]
    [(and (pair? form) (eq? (car form) 'array))
     (match form
       [(list 'array elem n)
        (unless (exact-nonnegative-integer? n)
          (errorf "array length must be a literal nonnegative integer: ~a" n))
        (make-array-type (parse-type-expr types elem) n)]
       [_ (errorf "bad array type: ~a" form)])]
    [else (errorf "bad type expression: ~a" form)]))

;; ---------------------------------------------------------------------------
;; 全局变量与函数头

(define (register-global! types globals acc form)
  (define b (parse-define-var types form))
  (define name (key-name (var-binding-key b)))
  (when (hash-has-key? globals name) (errorf "duplicate global ~a" name))
  (hash-set! globals name b)
  (set-box! acc (append (unbox acc) (list (cons form b)))))

(define (parse-define-var types form)
  (match form
    [(list 'define-var (list tname var) _ ...)
     (unless (symbol? var) (errorf "variable name must be a symbol: ~a" var))
     (var-binding (make-key var) (parse-type-expr types tname))]
    [_ (errorf "bad define-var: ~a" form)]))

;; 全局初值：v1 只接受字面量（整数/布尔）
(define (parse-global-init types form b)
  (define init-form
    (match form
      [(list _ _ i) i]
      [_ #f]))
  (define t (var-binding-type b))
  (define init
    (and init-form
         (cond
           [(exact-integer? init-form) (literal-expr #f init-form)]
           [(boolean? init-form) (literal-expr #f init-form)]
           [else (errorf "v1 slice: global initializer must be a literal: ~a" init-form)])))
  (define-var-expr t (var-binding-key b) init))

(define (register-define-fun! types funs globals form)
  (match form
    [(list 'define-fun name formals ret body ...)
     (register-fun! types funs globals name formals ret body)]
    [_ (errorf "bad define-fun: ~a" form)]))

(define (register-define-form! types funs globals form)
  (match form
    ;; (define (f (τ x) ...) -> τ body ...)
    [(list 'define (list name formals ...) '-> ret body ...)
     (register-fun! types funs globals name formals ret body)]
    ;; (define (τ name) init) —— 变量定义
    [(list 'define (list tname var) _ ...)
     (unless (and (symbol? tname) (symbol? var))
       (errorf "bad define: ~a" form))
     (when (hash-has-key? globals var) (errorf "duplicate global ~a" var))
     (define b (var-binding (make-key var) (parse-type-expr types tname)))
     (hash-set! globals var b)
     (errorf "v1 slice: module-level (define (τ name) init) must use define-var")]
    ;; (define name (lambda (formals) ret body ...))
    [(list 'define name (list 'lambda formals ret body ...))
     (register-fun! types funs globals name formals ret body)]
    [_ (errorf "bad define: ~a" form)]))

(define (register-fun! types funs globals name formals ret body)
  (unless (symbol? name) (errorf "function name must be a symbol: ~a" name))
  (when (hash-has-key? funs name) (errorf "duplicate function ~a" name))
  (define fmls
    (for/list ([f formals])
      (match f
        [(list tname vname)
         (unless (symbol? vname) (errorf "formal name must be a symbol: ~a" vname))
         (list (parse-type-expr types tname) (make-key vname) vname)]
        [_ (errorf "bad formal: ~a" f)])))
  (define ret-t (parse-type-expr types ret))
  (void body)
  (hash-set! funs name (fun-info (make-key name) fmls ret-t)))

;; ---------------------------------------------------------------------------
;; 函数体

(define (parse-define-fun-body types funs globals form)
  (match form
    [(list 'define-fun name _ _ _ ...)
     (parse-fun-body types funs globals (hash-ref funs name) (cddddr form))]
    [_ (errorf "bad define-fun: ~a" form)]))

(define (parse-define-form-body types funs globals form)
  (match form
    [(list 'define (list name _ ...) '-> _ body ...)
     (parse-fun-body types funs globals (hash-ref funs name) body)]
    [(list 'define name (list 'lambda _ _ body ...))
     (parse-fun-body types funs globals (hash-ref funs name) body)]
    [(list 'define _ _) #f]
    [_ (errorf "bad define: ~a" form)]))

(define (parse-fun-body types funs globals info body)
  (define scope (make-hash))
  (for ([f (fun-info-formals info)])
    (match-define (list t k n) f)
    (hash-set! scope n (var-binding k t)))
  (define exprs (parse-block types funs globals (list scope) body (fun-info-ret info)))
  (define-fun-expr (fun-info-ret info) (fun-info-key info) (fun-info-formals info)
                   (fun-info-ret info) (begin-expr #f exprs)))

;; ---------------------------------------------------------------------------
;; 块与语句（08 §2.1：前导 define-var 构成定义区）

(define (decl-form? types f)
  (define h (and (pair? f) (car f)))
  (or (eq? h 'define-var)
      (and (symbol? h) (type-env-has? types h)
           (pair? (cdr f)) (symbol? (cadr f)) (<= (length f) 3))))

(define (parse-block types funs globals scopes forms fun-ret)
  (define scope (make-hash))
  (define scopes* (cons scope scopes))
  (define-values (decls rest) (splitf-at forms (lambda (f) (decl-form? types f))))
  (define decl-exprs
    (for/list ([f decls])
      (define b (parse-define-var types f))
      (define name (key-name (var-binding-key b)))
      (when (hash-has-key? scope name) (errorf "duplicate local ~a" name))
      (hash-set! scope name b)
      (define init-form (match f [(list _ _ i) i] [_ #f]))
      (define init (and init-form (parse-expr types funs globals scopes* init-form fun-ret)))
      (define-var-expr (var-binding-type b) (var-binding-key b) init)))
  (append decl-exprs
          (for/list ([f rest]) (parse-expr types funs globals scopes* f fun-ret))))

(define (env-lookup scopes name)
  (for/fold ([found #f]) ([s scopes]) (or found (hash-ref s name #f))))
(define (env-global globals name) (hash-ref globals name #f))
(define (lookup types scopes globals name)
  (or (env-lookup scopes name) (env-global globals name)))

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
       [(list 'if c t) (if-expr #f (parse-expr types funs globals scopes c fun-ret)
                                (parse-expr types funs globals scopes t fun-ret)
                                (unit-expr #f))]
       [(list 'if c t e) (if-expr #f (parse-expr types funs globals scopes c fun-ret)
                                  (parse-expr types funs globals scopes t fun-ret)
                                  (parse-expr types funs globals scopes e fun-ret))]
       [_ (errorf "bad if: ~a" form)])]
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
    [(let) (parse-let types funs globals scopes form fun-ret)]
    [(asm) (parse-asm types funs globals scopes form fun-ret)]
    [(&)
     (match form
       [(list '& e)
        (define v (parse-expr types funs globals scopes e fun-ret))
        (unless (var-ref-expr? v) (errorf "(& x) needs a variable: ~a" e))
        (prim-app-expr #f '& (list v))]
       [_ (errorf "bad &: ~a" form)])]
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
    [(image-addr image-size image-align)
     (match form
       [(list h name) (literal-expr #f (list 'image-ref name (string->symbol (substring (symbol->string h) 6))))]
       [_ (errorf "bad ~a: ~a" head form)])]
    [(array-bytes)
     (match form
       [(list 'array-bytes tname) (prim-app-expr #f 'array-bytes (list (parse-type-expr types tname)))]
       [_ (errorf "bad array-bytes: ~a" form)])]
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
  (cond
    [(and (pair? target) (memq (car target) '(field-ref index-ref)))
     (assign-expr #f (parse-pair types funs globals scopes target fun-ret) rv)]
    [(and (pair? target) (= 2 (length target)))
     (match target
       [(list _ var) (assign-expr #f (parse-expr types funs globals scopes var fun-ret) rv)]
       [_ (errorf "bad set! target: ~a" target)])]
    [else (assign-expr #f (parse-expr types funs globals scopes target fun-ret) rv)]))

(define (parse-let types funs globals scopes form fun-ret)
  (match form
    [(list 'let bindings body ...)
     (define parsed
       (for/list ([b bindings])
         (match b
           [(list (list tname name) init)
            (unless (symbol? name) (errorf "let name must be a symbol: ~a" name))
            (list name (parse-type-expr types tname)
                  (parse-expr types funs globals scopes init fun-ret))]
           [_ (errorf "bad let binding: ~a" b)])))
     (define scope (make-hash))
     (define defs
       (for/list ([p parsed])
         (match-define (list name t init) p)
         (when (hash-has-key? scope name) (errorf "duplicate let binding ~a" name))
         (define b (var-binding (make-key name) t))
         (hash-set! scope name b)
         (define-var-expr t (var-binding-key b) init)))
     (define scopes* (cons scope scopes))
     (begin-expr #f (append defs (parse-block types funs globals scopes* body fun-ret)))]
    [_ (errorf "bad let: ~a" form)]))

(define (parse-asm types funs globals scopes form fun-ret)
  (match form
    [(list 'asm bind-form effects-form instr ...)
     (define bind
       (match bind-form
         [(list 'bind entries ...)
          (for/list ([e entries])
            (match e
              [(list v mode (list tname var))
               (unless (memq mode '(in out inout))
                 (errorf "asm bind mode must be in/out/inout: ~a" mode))
               (define t (parse-type-expr types tname))
               (define b (lookup types scopes globals var))
               (unless b (errorf "asm bind: unbound ~a" var))
               (list v mode (var-binding-key b) t)]
              [(list v 'temp (list tname))
               (list v 'temp #f (parse-type-expr types tname))]
              [_ (errorf "bad asm bind entry: ~a" e)]))]
         [_ (errorf "bad asm bind: ~a" bind-form)]))
     (define effects
       (match effects-form
         [(list 'effects es ...)
          (for ([e es])
            (unless (memq e '(:memory-read :memory-write :memory :trap))
              (errorf "unknown asm effect: ~a" e)))
          es]
         [_ (errorf "bad asm effects: ~a" effects-form)]))
     (asm-expr #f bind effects instr)]
    [_ (errorf "bad asm: ~a" form)]))
