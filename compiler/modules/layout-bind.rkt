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
         (struct-out module-def)
         parse-layout-binds
         check-layout-bind-targets)

(require racket/list
         racket/match)

;; 一个模块自己定义的 value/procedure。driver 从 rt-module 提取，
;; 供 layout-bind 检查使用；不要再用位置向量传 kind/type/init?/key。
(struct module-def (kind type init? key) #:transparent)

;; records: (listof raw-layout-bind)，由 driver 从 rt-module 提取
(struct layout-bind-spec (name symbol kind type init?) #:transparent)

;; 模块侧原始请求：名字 + 目标布局符号。
(struct raw-layout-bind (name symbol) #:transparent)

(define (parse-layout-binds body)
  (define out-rev '())
  (define seen (make-hash))
  (for ([d (in-list body)]
        #:when (and (pair? d) (eq? (car d) 'layout-bind)))
    (match d
      [(list 'layout-bind name sym)
       (unless (symbol? name) (err "layout-bind: id must be a symbol: ~a" name))
       (unless (symbol? sym) (err "layout-bind: layout symbol must be a symbol: ~a" sym))
       (when (hash-has-key? seen name)
         (err "duplicate layout-bind for ~a" name))
       (hash-set! seen name #t)
       (set! out-rev (cons (raw-layout-bind name sym) out-rev))]
      [_ (err "bad layout-bind form: ~a" d)]))
  (reverse out-rev))

;; defs : hash 本地名 -> module-def
;; 只认本模块的定义；import 进来的名字不在 defs 里（rt parse 的 defs 只含本模块）。
(define (check-layout-bind-targets binds defs)
  (for/list ([b (in-list binds)])
    (define name (raw-layout-bind-name b))
    (define sym (raw-layout-bind-symbol b))
    (define d (hash-ref defs name #f))
    (unless d
      (err "layout-bind ~a: must name a value defined in this module (not an import or local)" name))
    (when (eq? (module-def-kind d) 'procedure)
      (err "v1 slice: layout-bind of a procedure is not implemented yet (~a)" name))
    (layout-bind-spec name sym (module-def-kind d) (module-def-type d) (module-def-init? d))))

(define (err fmt . args) (apply error 'modules (string-append "modules: " fmt) args))
