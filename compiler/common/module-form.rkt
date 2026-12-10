#lang racket/base

;; module 形式的数据访问（12 §2）
;;
;; 只认 datum：`(module <path> <lang> <form> ...)`。展开器、graph、imagemap、driver
;; 都从这里取 header，避免模块层与 image-map 互相依赖。

(provide module-form?
         module-form-path
         module-form-lang
         module-form-body
         module-form-require-specs
         module-form-provide-specs)

(require racket/list
         racket/match)

(define (module-form? form)
  (and (pair? form) (eq? (car form) 'module) (>= (length form) 3)))

(define (module-form-path form)
  (match form [(list 'module path _ _ ...) path] [_ (err form)]))

(define (module-form-lang form)
  (match form [(list 'module _ lang _ ...) lang] [_ (err form)]))

(define (module-form-body form)
  (match form [(list 'module _ _ body ...) body] [_ (err form)]))

;; (require spec ...) / (provide spec ...) 的 spec 列表（源码序）
(define (module-form-require-specs form)
  (append*
   (for/list ([b (in-list (module-form-body form))]
              #:when (and (pair? b) (eq? (car b) 'require)))
     (cdr b))))

(define (module-form-provide-specs form)
  (append*
   (for/list ([b (in-list (module-form-body form))]
              #:when (and (pair? b) (eq? (car b) 'provide)))
     (cdr b))))

(define (err form) (error 'module-form "not a module form: ~a" form))
