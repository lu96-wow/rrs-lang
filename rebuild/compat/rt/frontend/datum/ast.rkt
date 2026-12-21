#lang racket/base

;; rt typed AST data shapes and structural traversal.

(provide
 typed-fun? make-typed-fun
 typed-fun-label typed-fun-name typed-fun-formals typed-fun-ret
 typed-fun-body typed-fun-src
 typed-formal? make-typed-formal
 typed-formal-key typed-formal-type typed-formal-name
 ast? ast-tag ast-src ast-type ast-fields ast-ref
 ast-literal ast-var ast-set ast-if ast-when ast-while ast-return
 ast-block ast-begin ast-let ast-call ast-lambda-ptr ast-call-ptr ast-prim
 ast-void ast-asm ast-define-var ast-vector-literal ast-make ast-zero
 ast-array-of ast-addr-of ast-read
 ast-block-exprs ast-let-bindings ast-let-body ast-call-target ast-call-rands
 ast-define-var-key ast-define-var-btype ast-define-var-init
 ast-when-test ast-when-body ast-while-test ast-while-body
 ast-if-test ast-if-then ast-if-else ast-return-value ast-set-place ast-set-value
 ast-literal-datum ast-var-key ast-lambda-ptr-target
 ast-prim-name ast-prim-rands
 ast-make-struct-type ast-make-fields ast-zero-target-type
 ast-array-of-elem-type ast-array-of-elems
 ast-vector-literal-elem-type ast-vector-literal-elems
 ast-addr-of-place ast-read-place
 ast-asm-bind ast-asm-fixed ast-asm-effects ast-asm-instrs
 ast-child-exprs ast-child-places
 make-prim-type prim-type? prim-type-value
 make-prim-field prim-field? prim-field-value
 let-binding? make-let-binding binding-key binding-type binding-init binding-src)

(require racket/list
         "../../compiler/common/sexp.rkt")

;; typed function

(define (typed-fun? x) (tagged-list? x 'typed-fun))
(define (make-typed-fun label name formals ret body src)
  (list 'typed-fun label name formals ret body src))
(define (typed-fun-label f) (list-ref f 1))
(define (typed-fun-name f) (list-ref f 2))
(define (typed-fun-formals f) (list-ref f 3))
(define (typed-fun-ret f) (list-ref f 4))
(define (typed-fun-body f) (list-ref f 5))
(define (typed-fun-src f) (list-ref f 6))

(define (typed-formal? x) (tagged-list? x 'typed-formal))
(define (make-typed-formal key type name) (list 'typed-formal key type name))
(define (typed-formal-key f) (list-ref f 1))
(define (typed-formal-type f) (list-ref f 2))
(define (typed-formal-name f) (list-ref f 3))

;; ---------------------------------------------------------------------------
;; typed ast

(define (ast? x) (tagged-list? x 'ast))
(define (ast-tag e) (list-ref e 1))
(define (ast-src e) (list-ref e 2))
(define (ast-type e) (list-ref e 3))
(define (ast-fields e) (cddddr e))
(define (ast-ref e i) (list-ref (ast-fields e) i))

(define (ast-literal src type datum) (list 'ast 'literal src type datum))
(define (ast-var src type key) (list 'ast 'var src type key))
(define (ast-set src type place value) (list 'ast 'set src type place value))
(define (ast-if src type test then else) (list 'ast 'if src type test then else))
(define (ast-when src type test body) (list 'ast 'when src type test body))
(define (ast-while src type test body) (list 'ast 'while src type test body))
(define (ast-return src type value) (list 'ast 'return src type value))
(define (ast-block src type exprs) (list 'ast 'block src type exprs))
(define (ast-begin src type exprs) (ast-block src type exprs))
(define (ast-let src type bindings body) (list 'ast 'let src type bindings body))
(define (ast-call src type label rands) (list 'ast 'call src type label rands))
(define (ast-lambda-ptr src type target) (list 'ast 'lambda-ptr src type target))
(define (ast-call-ptr src type target rands) (list 'ast 'call-ptr src type target rands))
(define (ast-prim src type name rands) (list 'ast 'prim src type name rands))
(define (ast-void src type) (ast-block src type '()))
(define (ast-define-var src key btype init)
  (list 'ast 'define-var src 'void key btype init))

(define (ast-block-exprs e) (ast-ref e 0))
(define (ast-let-bindings e) (ast-ref e 0))
(define (ast-let-body e) (ast-ref e 1))
(define (ast-call-target e) (ast-ref e 0))
(define (ast-call-rands e) (ast-ref e 1))
(define (ast-define-var-key e) (ast-ref e 0))
(define (ast-define-var-btype e) (ast-ref e 1))
(define (ast-define-var-init e) (ast-ref e 2))
(define (ast-when-test e) (ast-ref e 0))
(define (ast-when-body e) (ast-ref e 1))
(define (ast-while-test e) (ast-ref e 0))
(define (ast-while-body e) (ast-ref e 1))
(define (ast-if-test e) (ast-ref e 0))
(define (ast-if-then e) (ast-ref e 1))
(define (ast-if-else e) (ast-ref e 2))
(define (ast-return-value e) (ast-ref e 0))
(define (ast-set-place e) (ast-ref e 0))
(define (ast-set-value e) (ast-ref e 1))
(define (ast-vector-literal src type elem-type elems)
  (list 'ast 'vector-literal src type elem-type elems))
(define (ast-make src type struct-type fields)
  (list 'ast 'make src type struct-type fields))
(define (ast-zero src type target-type)
  (list 'ast 'zero src type target-type))
(define (ast-array-of src type elem-type elems)
  (list 'ast 'array-of src type elem-type elems))
(define (ast-addr-of src type place)
  (list 'ast 'addr-of src type place))
(define (ast-read src type place)
  (list 'ast 'read src type place))

;; (ast asm src type
;;      (bind ((asm-name mode source-key source-type) ...))
;;      (fixed ((asm-name preg) ...))
;;      (effects (effect ...))
;;      (instrs ((datum src) ...)))
(define (ast-asm src type bind fixed effects instrs)
  (list 'ast 'asm src type
        (list 'bind bind)
        (list 'fixed fixed)
        (list 'effects effects)
        (list 'instrs instrs)))
(define (ast-asm-bind e) (cadr (list-ref e 4)))
(define (ast-asm-fixed e) (cadr (list-ref e 5)))
(define (ast-asm-effects e) (cadr (list-ref e 6)))
(define (ast-asm-instrs e) (cadr (list-ref e 7)))

(define (ast-literal-datum e) (ast-ref e 0))
(define (ast-var-key e) (ast-ref e 0))
(define (ast-lambda-ptr-target e) (ast-ref e 0))
(define (ast-prim-name e) (ast-ref e 0))
(define (ast-prim-rands e) (ast-ref e 1))
(define (ast-make-struct-type e) (ast-ref e 0))
(define (ast-make-fields e) (ast-ref e 1))
(define (ast-zero-target-type e) (ast-ref e 0))
(define (ast-array-of-elem-type e) (ast-ref e 0))
(define (ast-array-of-elems e) (ast-ref e 1))
(define (ast-vector-literal-elem-type e) (ast-ref e 0))
(define (ast-vector-literal-elems e) (ast-ref e 1))
(define (ast-addr-of-place e) (ast-ref e 0))
(define (ast-read-place e) (ast-ref e 0))

;; Primitive operands that are not expressions are explicitly wrapped:
;;   (type τ) / (field-key fk)
(define (make-prim-type t) (list 'type t))
(define (prim-type? x)
  (and (pair? x) (eq? (car x) 'type) (= 2 (length x))))
(define (prim-type-value x) (cadr x))
(define (make-prim-field fk) (list 'field-key fk))
(define (prim-field? x)
  (and (pair? x) (eq? (car x) 'field-key) (= 2 (length x))))
(define (prim-field-value x) (cadr x))

;; Central child/place traversal derived from the node field definitions.
(define (ast-child-exprs e)
  (define tag (ast-tag e))
  (case tag
    [(literal var lambda-ptr zero asm) '()]
    [(define-var) (let ([i (ast-ref e 2)]) (if i (list i) '()))]
    [(set) (list (ast-ref e 1))]
    [(if) (list (ast-ref e 0) (ast-ref e 1) (ast-ref e 2))]
    [(when while) (list (ast-ref e 0) (ast-ref e 1))]
    [(return) (let ([v (ast-ref e 0)]) (if v (list v) '()))]
    [(block) (ast-ref e 0)]
    [(let) (append (map binding-init (ast-ref e 0))
                   (list (ast-ref e 1)))]
    [(call) (ast-ref e 1)]
    [(call-ptr) (cons (ast-ref e 0) (ast-ref e 1))]
    [(prim) (filter ast? (ast-ref e 1))]
    [(addr-of read) '()]
    [(make) (map cdr (ast-ref e 1))]
    [(array-of vector-literal) (ast-ref e 1)]
    [else (error 'rt-datum "unknown ast tag in ast-child-exprs: ~a" tag)]))

(define (ast-child-places e)
  (define tag (ast-tag e))
  (case tag
    [(set addr-of read) (list (ast-ref e 0))]
    [(literal var define-var if when while return block let call call-ptr
       lambda-ptr prim make zero array-of vector-literal asm)
     '()]
    [else (error 'rt-datum "unknown ast tag in ast-child-places: ~a" tag)]))

(define (let-binding? x) (tagged-list? x 'binding))
(define (make-let-binding key type init [src #f]) (list 'binding key type init src))
(define (binding-key b) (list-ref b 1))
(define (binding-type b) (list-ref b 2))
(define (binding-init b) (list-ref b 3))
(define (binding-src b) (list-ref b 4))
