#lang racket/base

;; layout-bind 的模块侧语义（12 §6）
;;
;;   (layout-bind <id> <layout-symbol>)
;;
;; 这里只做两件事：
;;   1. 从 module 体里认出字面 `(layout-bind id sym)`；
;;   2. 检查 id 解析到**本模块自己定义**的 value/procedure。
;; 链接侧（符号存在、kind/flags/size/align）在 imagemap/link.rkt（11 §3.7）。

(provide (struct-out layout-bind-spec)
         parse-layout-binds
         check-layout-bind-targets)

(require racket/list
         racket/match)

;; records: (list (list path name kind type init?))，由 driver 从 rt-module 提取
(struct layout-bind-spec (name symbol kind type init?) #:transparent)

(define (parse-layout-binds body)
  (define out '())
  (for ([d (in-list body)]
        #:when (and (pair? d) (eq? (car d) 'layout-bind)))
    (match d
      [(list 'layout-bind name sym)
       (unless (symbol? name) (err "layout-bind: id must be a symbol: ~a" name))
       (unless (symbol? sym) (err "layout-bind: layout symbol must be a symbol: ~a" sym))
       (when (findf (lambda (b) (eq? (layout-bind-spec-name b) name)) out)
         (err "duplicate layout-bind for ~a" name))
       (set! out (append out (list (cons name sym))))]
      [_ (err "bad layout-bind form: ~a" d)]))
  out)

;; defs : hash 本地名 -> (vector kind type init?)
;; 只认本模块的定义；import 进来的名字不在 defs 里（rt parse 的 defs 只含本模块）。
(define (check-layout-bind-targets binds defs)
  (for/list ([b (in-list binds)])
    (match-define (cons name sym) b)
    (define d (hash-ref defs name #f))
    (unless d
      (err "layout-bind ~a: must name a value defined in this module (not an import or local)" name))
    (define kind (vector-ref d 0))
    (define type (vector-ref d 1))
    (define init? (vector-ref d 2))
    (when (eq? kind 'procedure)
      (err "v1 slice: layout-bind of a procedure is not implemented yet (~a)" name))
    (layout-bind-spec name sym kind type init?)))

(define (err fmt . args) (apply error 'modules (string-append "modules: " fmt) args))
