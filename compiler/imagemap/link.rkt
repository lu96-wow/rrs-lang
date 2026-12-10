#lang racket/base

;; layout-bind 的链接侧（11 §3.7、L11）
;;
;; 输入：image-layout（地址已定）+ 模块侧检查过的记录
;; 输出：绑定了 `bind` 的 image-layout + pinned 表（key -> 地址），给 lower 用。

(provide (struct-out pinned)
         (struct-out layout-bind-request)
         resolve-layout-bindings
         image-layout-with-binds)

(require racket/list
         racket/match
         "../common/api.rkt"
         "layout.rkt")

(struct pinned (addr size align) #:transparent)

;; driver 把模块侧检查过的 layout-bind 交给链接侧时使用的纯数据请求。
(struct layout-bind-request (path name key kind type symbol) #:transparent)

(define (err fmt . args) (apply error 'imagemap (string-append "image-map: " fmt) args))

(define (image-layout-with-binds l binds)
  (struct-copy image-layout l [binds binds]))

;; records : (listof layout-bind-request)
;; 返回 (values image-layout' pinned-hash)
(define (resolve-layout-bindings layout records)
  (define used-symbols (make-hash))
  (define pinned (make-hash))
  (define binds
    (for/list ([r (in-list records)])
      (define path (layout-bind-request-path r))
      (define name (layout-bind-request-name r))
      (define key (layout-bind-request-key r))
      (define kind (layout-bind-request-kind r))
      (define type (layout-bind-request-type r))
      (define sym-name (layout-bind-request-symbol r))
      (define s (lookup-symbol layout sym-name))
      (unless s (err "layout-bind ~a: unknown layout symbol ~a" name sym-name))
      (when (auto-symbol-name? layout sym-name)
        (err "layout-bind ~a: ~a is an automatic symbol, not an explicit one" name sym-name))
      (when (hash-has-key? used-symbols sym-name)
        (err "layout-bind ~a: layout symbol ~a is already bound to ~a"
             name sym-name (hash-ref used-symbols sym-name)))
      (hash-set! used-symbols sym-name name)
      (define skind (layout-symbol-kind s))
      (define sflags (layout-symbol-flags s))
      (when (eq? kind 'procedure)
        (err "v1 slice: layout-bind of a procedure is not implemented yet (~a)" name))
      (unless (memq skind '(data bss mmio))
        (err "layout-bind ~a: variable target must be data/bss/mmio, got ~a" name skind))
      (unless (memq 'w sflags)
        (err "layout-bind ~a: variable target ~a must be writable (flags w)" name sym-name))
      (when (eq? skind 'mmio)
        (when (type-value? type)
          (err "layout-bind ~a: mmio target cannot be a `val`" name))
        (unless (type-raw? type)
          (err "layout-bind ~a: mmio target must be a raw rt type" name)))
      ;; size/align：来自 module-symbol.type；布局符号的 size 是容量
      (define tsize (type-size type))
      (define talign (max 1 (type-align type)))
      (when (and (> (layout-symbol-size s) 0)
                 (< (layout-symbol-size s) tsize))
        (err "layout-bind ~a: symbol ~a capacity ~a < type size ~a"
             name sym-name (layout-symbol-size s) tsize))
      (when (< (layout-symbol-align s) talign)
        (err "layout-bind ~a: symbol ~a align ~a < type align ~a"
             name sym-name (layout-symbol-align s) talign))
      (define addr (layout-symbol-addr s))
      (define ms (make-module-symbol (make-label-chain (append (path-list path) (list name)))
                                     'value 'variable type))
      (hash-set! pinned key (vector addr tsize talign))
      (layout-binding ms sym-name addr tsize talign)))
  (values (image-layout-with-binds layout binds) pinned))

(define (path-list p) (if (symbol? p) (list p) p))
