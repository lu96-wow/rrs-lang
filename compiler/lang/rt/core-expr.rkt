#lang racket/base

;; rt 的 core-expr（08 §2）
;;
;; 类型 / key / 槽与帧布局已经拆到 common/、types/、core/；这里只留
;; rt-module 与全部 core-expr 节点，不重导出其他边界。

(provide (struct-out rt-module)
         (struct-out define-var-expr)
         (struct-out define-fun-expr)
         (struct-out assign-expr)
         (struct-out if-expr)
         (struct-out when-expr)
         (struct-out while-expr)
         (struct-out return-expr)
         (struct-out begin-expr)
         (struct-out call-expr)
         (struct-out lambda-ptr-expr)
         (struct-out call-ptr-expr)
         (struct-out prim-app-expr)
         (struct-out asm-expr)
         (struct-out var-ref-expr)
         (struct-out void-expr)
         (struct-out literal-expr)
         (struct-out field-ref-expr)
         (struct-out index-ref-expr)
         (struct-out deref-expr)
         (struct-out addr-of-expr)
         (struct-out make-expr)
         (struct-out zero-expr)
         (struct-out array-of-expr)
         expr-type
         expr-src
         set-expr-type)

(require racket/list
         racket/match
         racket/string
         "../../common/api.rkt"
         "../../types/api.rkt")

;; ---------------------------------------------------------------------------
;; core-expr（08 §2）
;;
;; `field-ref` / `index-ref` 是内部节点：它们既是右值也是 `set!` 的左值。
;; `exports` : hash 本地名 -> (cons 'variable var-binding) | (cons 'procedure fun-info)
;;             只有 provide 列出的名字才在里面（MO4）。

(struct rt-module (path types structs inits defs exports) #:transparent)
;; src : source | #f（design/notes/srcloc-mapping.md）
(struct define-var-expr (type key init src) #:transparent)
(struct define-fun-expr (type key formals ret body src) #:transparent)
(struct assign-expr (type target rhs src) #:transparent)
(struct if-expr (type test then else src) #:transparent)
(struct when-expr (type test body src) #:transparent)   ; body : (listof expr)，块
(struct while-expr (type test body src) #:transparent)
(struct return-expr (type value src) #:transparent)
(struct begin-expr (type exprs src) #:transparent)
(struct call-expr (type target rands src) #:transparent)
(struct lambda-ptr-expr (type target src) #:transparent) ; target : define-fun key
(struct call-ptr-expr (type target rands key src) #:transparent) ; key : target function key (filled by typecheck)
(struct prim-app-expr (type prim rands src) #:transparent)
(struct asm-expr (type bind effects instrs src) #:transparent)
(struct var-ref-expr (type key src) #:transparent)
(struct void-expr (type src) #:transparent)
(struct literal-expr (type datum src) #:transparent)
(struct field-ref-expr (type base struct field addr? src) #:transparent)
;; `struct` = #f 表示 typed place 形式：(field-ref place field)，由 typecheck
;; 从 base 类型推断 struct；field 是引用处的 field hname。
(struct index-ref-expr (type base elem-type index addr? src) #:transparent)
;; `elem-type` = #f 表示 typed place 形式：(index-ref place index)，由 typecheck
;; 从 base 的 array 类型推断；成功时 elem-type 存 array 类型。
(struct deref-expr (type base target src) #:transparent) ; target : explicit type | #f
(struct addr-of-expr (type place src) #:transparent)
(struct make-expr (type struct fields src) #:transparent) ; fields : (listof (cons hname expr))
(struct zero-expr (type src) #:transparent)
(struct array-of-expr (type elem exprs src) #:transparent) ; type : array type

(define (expr-type e)
  (cond
    [(define-var-expr? e) (define-var-expr-type e)]
    [(define-fun-expr? e) (define-fun-expr-type e)]
    [(assign-expr? e) (assign-expr-type e)]
    [(if-expr? e) (if-expr-type e)]
    [(when-expr? e) (when-expr-type e)]
    [(while-expr? e) (while-expr-type e)]
    [(return-expr? e) (return-expr-type e)]
    [(begin-expr? e) (begin-expr-type e)]
    [(call-expr? e) (call-expr-type e)]
    [(lambda-ptr-expr? e) (lambda-ptr-expr-type e)]
    [(call-ptr-expr? e) (call-ptr-expr-type e)]
    [(prim-app-expr? e) (prim-app-expr-type e)]
    [(asm-expr? e) (asm-expr-type e)]
    [(var-ref-expr? e) (var-ref-expr-type e)]
    [(void-expr? e) (void-expr-type e)]
    [(literal-expr? e) (literal-expr-type e)]
    [(field-ref-expr? e) (field-ref-expr-type e)]
    [(index-ref-expr? e) (index-ref-expr-type e)]
    [(deref-expr? e) (deref-expr-type e)]
    [(addr-of-expr? e) (addr-of-expr-type e)]
    [(make-expr? e) (make-expr-type e)]
    [(zero-expr? e) (zero-expr-type e)]
    [(array-of-expr? e) (array-of-expr-type e)]
    [else #f]))

(define (expr-src e)
  (cond
    [(define-var-expr? e) (define-var-expr-src e)]
    [(define-fun-expr? e) (define-fun-expr-src e)]
    [(assign-expr? e) (assign-expr-src e)]
    [(if-expr? e) (if-expr-src e)]
    [(when-expr? e) (when-expr-src e)]
    [(while-expr? e) (while-expr-src e)]
    [(return-expr? e) (return-expr-src e)]
    [(begin-expr? e) (begin-expr-src e)]
    [(call-expr? e) (call-expr-src e)]
    [(lambda-ptr-expr? e) (lambda-ptr-expr-src e)]
    [(call-ptr-expr? e) (call-ptr-expr-src e)]
    [(prim-app-expr? e) (prim-app-expr-src e)]
    [(asm-expr? e) (asm-expr-src e)]
    [(var-ref-expr? e) (var-ref-expr-src e)]
    [(void-expr? e) (void-expr-src e)]
    [(literal-expr? e) (literal-expr-src e)]
    [(field-ref-expr? e) (field-ref-expr-src e)]
    [(index-ref-expr? e) (index-ref-expr-src e)]
    [(deref-expr? e) (deref-expr-src e)]
    [(addr-of-expr? e) (addr-of-expr-src e)]
    [(make-expr? e) (make-expr-src e)]
    [(zero-expr? e) (zero-expr-src e)]
    [(array-of-expr? e) (array-of-expr-src e)]
    [else #f]))

(define (set-expr-type e t)
  (cond
    [(define-var-expr? e) (struct-copy define-var-expr e [type t])]
    [(define-fun-expr? e) (struct-copy define-fun-expr e [type t])]
    [(assign-expr? e) (struct-copy assign-expr e [type t])]
    [(if-expr? e) (struct-copy if-expr e [type t])]
    [(when-expr? e) (struct-copy when-expr e [type t])]
    [(while-expr? e) (struct-copy while-expr e [type t])]
    [(return-expr? e) (struct-copy return-expr e [type t])]
    [(begin-expr? e) (struct-copy begin-expr e [type t])]
    [(call-expr? e) (struct-copy call-expr e [type t])]
    [(lambda-ptr-expr? e) (struct-copy lambda-ptr-expr e [type t])]
    [(call-ptr-expr? e) (struct-copy call-ptr-expr e [type t])]
    [(prim-app-expr? e) (struct-copy prim-app-expr e [type t])]
    [(asm-expr? e) (struct-copy asm-expr e [type t])]
    [(var-ref-expr? e) (struct-copy var-ref-expr e [type t])]
    [(void-expr? e) (struct-copy void-expr e [type t])]
    [(literal-expr? e) (struct-copy literal-expr e [type t])]
    [(field-ref-expr? e) (struct-copy field-ref-expr e [type t])]
    [(index-ref-expr? e) (struct-copy index-ref-expr e [type t])]
    [(deref-expr? e) (struct-copy deref-expr e [type t])]
    [(addr-of-expr? e) (struct-copy addr-of-expr e [type t])]
    [(make-expr? e) (struct-copy make-expr e [type t])]
    [(zero-expr? e) (struct-copy zero-expr e [type t])]
    [(array-of-expr? e) (struct-copy array-of-expr e [type t])]
    [else e]))

