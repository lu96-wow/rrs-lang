#lang racket/base

;; 表面声明 -> core 声明（07 §3.1、changes/0017）
;;
;; 这一层是纯语法归一，只在声明位置调用：
;;
;;   (define (τ name) [init])                    -> (define-var (τ name) [init])
;;   (define (f (τ x) ...) τ body ...)           -> (define-fun f ((τ x) ...) τ body ...)
;;   (define f (lambda ((τ x) ...) τ body ...))  -> (define-fun f ((τ x) ...) τ body ...)
;;
;; 输出只含 define-var / define-fun。判定变量声明时需要一个“τ 能否解析成
;; 已声明类型”的回调；本模块不依赖 type-env/scope，避免 scope 与 desugar 循环依赖。
;;
;; 判定顺序很重要：先认函数形状，再认变量形状，避免 (f (τ x) ...) 与
;; (τ name) 在“第二个元素是二元列表”上互相误判。

(provide normalize-declaration-form)

(require racket/match)

(define (errorf fmt . args) (apply error 'rt-desugar fmt args))

;; form    : module/block 顶层的声明 datum
;; type-parser : datum -> any；无效类型应抛 exn:fail?
(define (normalize-declaration-form form type-parser)
  (case (car form)
    [(define) (normalize-define-form form type-parser)]
    [(define-var define-fun) form]
    [else (errorf "not a declaration form: ~a" form)]))

(define (normalize-define-form form type-parser)
  (match form
    ;; 旧语法：显式 ->。现在不再接受，给出明确提示。
    [(list 'define (list name formals ...) '-> _ ...)
     #:when (symbol? name)
     (errorf "define function syntax does not use ->; expected (define (f (τ x) ...) τ body ...): ~a"
             form)]
    ;; 函数：(define (f (τ x) ...) τ body ...)
    ;; 先认函数形状，避免和变量 (define (τ name) init) 混淆。
    [(list 'define (list name formals ...) ret body ...)
     #:when (and (symbol? name) (andmap formal-shape? formals))
     (append (list 'define-fun name formals ret) body)]
    ;; 函数：lambda 必须紧跟在名字后面；lambda 只允许作为 define 的 RHS（07 §3）
    [(list 'define name (list 'lambda formals ret body ...))
     #:when (symbol? name)
     (append (list 'define-fun name formals ret) body)]
    ;; 变量：第二个元素是 (τ name)，且 τ 确实能解析成已声明类型
    [(list 'define (list tname name) init ...)
     #:when (and (symbol? name) (known-type-expr? type-parser tname))
     (case (length init)
       [(0) (list 'define-var (list tname name))]
       [(1) (list 'define-var (list tname name) (car init))]
       [else (errorf "define variable expects at most one initializer: ~a" form)])]
    ;; 看起来像 (define (τ name) ...)，但 τ 不是已知类型：给出比“bad define”更准的错误
    [(list 'define (list tname name) _ ...)
     #:when (and (symbol? name)
                 (or (symbol? tname)
                     (and (pair? tname) (memq (car tname) '(struct array lambda-ptr)))))
     (errorf "define: ~a is not a declared type name: ~a" tname form)]
    [_ (errorf "bad define: expected (define (τ name) [init]), (define (f (τ x) ...) τ body ...), or (define f (lambda ((τ x) ...) τ body ...)): ~a" form)]))

(define (formal-shape? f)
  (and (list? f) (= 2 (length f)) (symbol? (cadr f))))

(define (known-type-expr? type-parser t)
  (with-handlers ([exn:fail? (lambda (_) #f)])
    (type-parser t)
    #t))
