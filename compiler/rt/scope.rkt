#lang racket/base

;; rt 作用域与声明收集（0011 §4、§10.4）
;;
;; 本模块负责“名字先于表达式”的部分：
;;   - 类型名收集与布局解析（允许类型前向引用，禁止按值递归）
;;   - 函数签名 / 全局变量类型
;;   - require 导入
;;   - module 级 initializer 的源码顺序
;;
;; parse 只消费这里建立好的 scope；不再自己做 module 第一遍登记。

(provide (struct-out var-binding)
         (struct-out fun-info)
         (struct-out module-var-decl)
         (struct-out module-fun-decl)
         (struct-out module-scope)
         (struct-out local-scope)
         build-module-scope
         parse-type-expr
         parse-define-var
         empty-local-scope
         local-scope-push
         local-scope-add!
         local-scope-lookup)

(require racket/list
         racket/match
         "../common/api.rkt")

;; ---------------------------------------------------------------------------
;; 绑定

(struct var-binding (key type) #:transparent)
(struct fun-info (key formals ret) #:transparent)   ; formals : (list (type key name))

(define (errorf fmt . args) (apply error 'rt-scope fmt args))


;; ---------------------------------------------------------------------------
;; local scope
;;
;; 一个 local-scope 是若干 frame 的链；每个 block/let 先 push 一个 frame，
;; 再把该定义区的全部名字绑定进去。查找从新到旧。

(struct local-scope (frames) #:transparent)
;; frames : (listof hash name -> var-binding)，新在前

(define (empty-local-scope) (local-scope '()))

(define (local-scope-push ls)
  (local-scope (cons (make-hash) (local-scope-frames ls))))

(define (local-scope-add! ls name b)
  (define frame (car (local-scope-frames ls)))
  (when (hash-has-key? frame name)
    (errorf "duplicate local binding ~a" name))
  (hash-set! frame name b))

(define (local-scope-lookup ls name)
  (for/fold ([found #f]) ([frame (in-list (local-scope-frames ls))])
    (or found (hash-ref frame name #f))))

;; ---------------------------------------------------------------------------
;; 模块级声明

;; 按源码顺序记录模块级声明；parse 直接消费这个列表，
;; 不再把 global 和 function 分成两段输出。
(struct module-var-decl (form binding init-form) #:transparent)
(struct module-fun-decl (form info body) #:transparent)

(struct module-scope
  (path types structs funs globals decls)
  #:transparent)
;; types   : type-env
;; structs : (listof type)，源码序
;; funs    : hash name -> fun-info
;; globals : hash name -> var-binding
;; decls   : (listof module-var-decl | module-fun-decl)，源码序

(define (define-var-init-form form)
  (match form
    [(list 'define-var _ init) init]
    [(list 'define-var _) #f]
    [_ #f]))

(define (build-module-scope path body #:imports [imports (hash)])
  (define types (make-type-env))
  (define funs (make-hash))
  (define globals (make-hash))

  ;; 导入名先占位：引用解析到提供者的 key（别名，不复制 code/槽）
  (for ([(name entry) (in-hash imports)])
    (case (car entry)
      [(variable) (hash-set! globals name (cdr entry))]
      [(procedure) (hash-set! funs name (cdr entry))]
      [else (errorf "bad import entry for ~a" name)]))

  ;; 1) 类型名：先全部登记，再按依赖解析布局。
  (define type-forms
    (for/list ([form body]
               #:when (and (pair? form) (memq (car form) '(struct layout-struct))))
      form))
  (define type-names
    (for/list ([form type-forms])
      (match form
        [(list (or 'struct 'layout-struct) name _ ...)
         (unless (symbol? name) (errorf "type name must be a symbol: ~a" name))
         (when (type-env-has? types name) (errorf "duplicate type ~a" name))
         name]
        [_ (errorf "bad type form: ~a" form)])))
  (when (duplicate? type-names)
    (errorf "duplicate type declaration"))
  (define resolved-types (resolve-type-forms types type-forms))
  (define structs resolved-types)

  ;; 2) 函数签名 / 全局变量；按源码序登记，并保留声明序。
  (define decls-rev '())
  (for ([form body])
    (define head (and (pair? form) (car form)))
    (cond
      [(memq head '(struct layout-struct)) (void)]
      [(eq? head 'define-fun)
       (define-values (info fbody) (register-define-fun! types funs globals form))
       (set! decls-rev (cons (module-fun-decl form info fbody) decls-rev))]
      [(eq? head 'define)
       (define-values (info fbody) (register-define-form! types funs globals form))
       (set! decls-rev (cons (module-fun-decl form info fbody) decls-rev))]
      [(eq? head 'define-var)
       (define b (register-global! types funs globals form))
       (set! decls-rev (cons (module-var-decl form b (define-var-init-form form)) decls-rev))]
      [(memq head '(provide require layout-bind override)) (void)]
      [else (errorf "v1 slice: unsupported module-level form: ~a" form)]))

  (module-scope path types structs funs globals (reverse decls-rev)))

(define (duplicate? xs)
  (define seen (make-hash))
  (for/or ([x (in-list xs)])
    (if (hash-has-key? seen x)
        #t
        (begin (hash-set! seen x #t) #f))))

;; ---------------------------------------------------------------------------
;; 类型声明与布局

(define (resolve-type-forms types forms)
  ;; 返回与 forms 同序的 type 列表。
  (define names
    (for/list ([f forms])
      (match f [(list _ name _ ...) name] [_ (errorf "bad type form: ~a" f)])))
  (define pending (map cons names forms))
  (define (ready? entry)
    (for/and ([dep (in-list (type-form-deps (cdr entry)))])
      (type-env-has? types dep)))
  (define (loop pending)
    (cond
      [(null? pending) (void)]
      [else
       (define-values (ready rest) (partition ready? pending))
       (when (null? ready)
         (errorf "unresolved or recursive type declarations: ~a"
                 (map car pending)))
       (for ([entry (in-list ready)])
         (define t (parse-struct-decl types (cdr entry)))
         (void t))
       (loop rest)]))
  (loop pending)
  (for/list ([name names])
    (or (type-env-lookup types name)
        (errorf "internal: unresolved type ~a" name))))

(define (type-form-deps form)
  (match form
    [(list 'struct _ fields)
     (append* (for/list ([f fields])
                (match f
                  [(list _ ft) (type-expr-deps ft)]
                  [_ (errorf "struct field must be (name type): ~a" f)])))]
    [(list 'layout-struct _ opts ...)
     (define fields-form
       (findf (lambda (o) (and (list? o) (or (null? o) (list? (car o)))))
              (filter (lambda (o) (not (and (pair? o) (memq (car o) '(size align))))) opts)))
     (unless fields-form (errorf "layout-struct needs a field list: ~a" form))
     (append* (for/list ([f fields-form])
                (match f
                  [(list _ ft _) (type-expr-deps ft)]
                  [_ (errorf "layout-struct field must be (name type offset): ~a" f)])))]
    [_ '()]))

(define (type-expr-deps t)
  (cond
    [(symbol? t) (list t)]
    [(and (pair? t) (eq? (car t) 'struct))
     (match t [(list 'struct name) (list name)] [_ (errorf "bad struct type: ~a" t)])]
    [(and (pair? t) (eq? (car t) 'array))
     (match t [(list 'array elem _) (type-expr-deps elem)] [_ (errorf "bad array type: ~a" t)])]
    [(and (pair? t) (eq? (car t) 'lambda-ptr))
     (match t
       [(list 'lambda-ptr params ret)
        (append (append* (map type-expr-deps params)) (type-expr-deps ret))]
       [_ '()])]
    [else '()]))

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
  (define-values (out-rev _cur _align)
    (for/fold ([out '()] [cur 0] [align 1]) ([f fields])
      (match-define (list fname ft) f)
      (define a (max 1 (type-align ft)))
      (define off (align-up cur a))
      (values (cons (list fname ft off) out) (+ off (type-size ft)) (max align a))))
  (make-struct-type name (reverse out-rev)))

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
    [(and (pair? form) (eq? (car form) 'lambda-ptr))
     (match form
       [(list 'lambda-ptr params ret)
        (unless (list? params)
          (errorf "lambda-ptr formals must be a list: ~a" params))
        (lambda-ptr-type (for/list ([p (in-list params)]) (parse-type-expr types p))
                         (parse-type-expr types ret))]
       [_ (errorf "bad lambda-ptr type: ~a" form)])]
    [else (errorf "bad type expression: ~a" form)]))

;; ---------------------------------------------------------------------------
;; 全局变量与函数头

(define (register-global! types funs globals form)
  (define b (parse-define-var types form))
  (define name (key-name (var-binding-key b)))
  (when (or (hash-has-key? globals name) (hash-has-key? funs name))
    (errorf "duplicate module-level name ~a" name))
  (hash-set! globals name b)
  b)

(define (parse-define-var types form)
  (match form
    [(list 'define-var (list tname var) _ ...)
     (unless (symbol? var) (errorf "variable name must be a symbol: ~a" var))
     (var-binding (make-key var) (parse-type-expr types tname))]
    [_ (errorf "bad define-var: ~a" form)]))

(define (register-define-fun! types funs globals form)
  (match form
    [(list 'define-fun name formals ret body ...)
     (values (register-fun! types funs globals name formals ret body) body)]
    [_ (errorf "bad define-fun: ~a" form)]))

(define (register-define-form! types funs globals form)
  (match form
    ;; (define (f (τ x) ...) -> τ body ...)
    [(list 'define (list name formals ...) '-> ret body ...)
     (values (register-fun! types funs globals name formals ret body) body)]
    ;; (define (τ name) init) —— 0011 §6：删除变量 define 糖
    [(list 'define (list tname var) _ ...)
     (errorf "v1: variable definitions must use define-var: ~a" form)]
    ;; (define name (lambda (formals) ret body ...))
    [(list 'define name (list 'lambda formals ret body ...))
     (values (register-fun! types funs globals name formals ret body) body)]
    [_ (errorf "bad define: ~a" form)]))

(define (register-fun! types funs globals name formals ret body)
  (unless (symbol? name) (errorf "function name must be a symbol: ~a" name))
  (when (type-env-has? types name)
    (errorf "function name ~a collides with a type name" name))
  (when (or (hash-has-key? funs name) (hash-has-key? globals name))
    (errorf "duplicate module-level name ~a" name))
  (define fmls
    (for/list ([f formals])
      (match f
        [(list tname vname)
         (unless (symbol? vname) (errorf "formal name must be a symbol: ~a" vname))
         (list (parse-type-expr types tname) (make-key vname) vname)]
        [_ (errorf "bad formal: ~a" f)])))
  (define ret-t (parse-type-expr types ret))
  (void body)
  (define info (fun-info (make-key name) fmls ret-t))
  (hash-set! funs name info)
  info)
