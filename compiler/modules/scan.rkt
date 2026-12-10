#lang racket/base

;; 模块协议预扫描（0011 §10.4）
;;
;; 目标：`require` / `provide` / `layout-bind` / `bind-rt-entry` 可以出现在
;; module body 的任意顶层位置；module 顶层的 `begin` 先展平，再识别协议形式。
;;
;; 本文件只做语法层扫描，不解析 require spec，也不解析类型/绑定。
;; 输出保留源码顺序，供 graph / driver / scope 使用。

(provide (struct-out module-scan)
         scan-module
         flatten-module-begin)

(require racket/list
         racket/match
         "../common/api.rkt")

(struct module-scan (path lang requires provides layout-binds rt-entries body)
  #:transparent)
;; path          : symbol | (listof symbol)
;; lang          : symbol
;; requires      : (listof datum)，源码顺序
;; provides      : (listof datum)，源码顺序
;; layout-binds  : (listof datum)，源码顺序
;; rt-entries    : (listof datum)，源码顺序
;; body          : (listof datum)，已移除协议形式并展平 module 顶层 begin

(define (err fmt . args)
  (apply error 'modules-scan (string-append "modules: " fmt) args))

(define (scan-module form)
  (unless (module-form? form) (err "not a module form: ~a" form))
  (define path (module-form-path form))
  (define lang (module-form-lang form))
  (define body (flatten-module-begin (module-form-body form)))
  (define requires-rev '())
  (define provides-rev '())
  (define layout-binds-rev '())
  (define rt-entries-rev '())
  (define rest-rev '())
  (for ([d (in-list body)])
    (define head (and (pair? d) (car d)))
    (case head
      [(require) (set! requires-rev (append (reverse (cdr d)) requires-rev))]
      [(provide) (set! provides-rev (append (reverse (cdr d)) provides-rev))]
      [(layout-bind) (set! layout-binds-rev (cons d layout-binds-rev))]
      [(bind-rt-entry) (set! rt-entries-rev (cons d rt-entries-rev))]
      [else (set! rest-rev (cons d rest-rev))]))
  (module-scan path lang
               (reverse requires-rev)
               (reverse provides-rev)
               (reverse layout-binds-rev)
               (reverse rt-entries-rev)
               (reverse rest-rev)))

;; 只展平“顶层”的 begin：begin 出现在表达式内部时不在这里处理。
(define (flatten-module-begin forms)
  (append*
   (for/list ([d (in-list forms)])
     (match d
       [(list 'begin body ...) (flatten-module-begin body)]
       [_ (list d)]))))
