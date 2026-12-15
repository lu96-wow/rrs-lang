#lang racket/base

;; rt frontend data: typed AST, storage-plan, and the minimal declarations
;; needed by `lower`.
;;
;; All public shapes are printable s-exp.  Lower consumes these directly and
;; emits core IR; it does not look at syntax or scope.

(provide
 ;; typed function
 typed-fun? make-typed-fun
 typed-fun-label typed-fun-name typed-fun-formals typed-fun-ret
 typed-fun-body typed-fun-src
 typed-formal? make-typed-formal
 typed-formal-key typed-formal-type typed-formal-name

 ;; typed ast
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
 let-binding? make-let-binding binding-key binding-type binding-init binding-src

 ;; place
 place? place-tag place-src place-type place-fields place-ref
 place-var place-field place-index place-deref
 place-deref-explicit place-base-place place-child-exprs

 ;; storage plan
 storage-plan? make-storage-plan
 storage-plan-vregs storage-plan-slots storage-plan-params storage-plan-sret
 storage-plan-module? make-storage-plan-module storage-plan-module-entries
 plan-vreg? make-plan-vreg
 plan-vreg-id plan-vreg-key plan-vreg-type plan-vreg-kind plan-vreg-name
 plan-slot? make-plan-slot
 plan-slot-id plan-slot-key plan-slot-kind plan-slot-type plan-slot-name
 plan-param? make-plan-param
 plan-param-index plan-param-key plan-param-slot

 ;; module + declarations
 rt-module? make-rt-module
 rt-module-path rt-module-globals rt-module-funs
 rt-global? make-rt-global
 rt-global-key rt-global-label rt-global-type rt-global-init

 rt-declarations? make-rt-declarations
 rt-declarations-path rt-declarations-types rt-declarations-funs
 rt-declarations-globals rt-declarations-structs
 rt-declarations-exports rt-declarations-imports
 type-decl? make-type-decl type-decl-key type-decl-name type-decl-type
 export-decl? make-export-decl export-decl-name export-decl-space export-decl-key
 import-decl? make-import-decl import-decl-name import-decl-space import-decl-key
 rt-imports? make-rt-imports
 rt-imports-bindings rt-imports-funs rt-imports-globals
 rt-imports-types rt-imports-structs
 fun-decl? make-fun-decl
 fun-decl-key fun-decl-label fun-decl-ret fun-decl-param-types
 entry-function? make-entry-function
 entry-function-key entry-function-label
 global-decl? make-global-decl
 global-decl-key global-decl-label global-decl-type
 struct-decl? make-struct-decl
 struct-decl-key struct-decl-size struct-decl-align struct-decl-fields
 decl-fun decl-global decl-struct struct-field-offset)

(require racket/list
         "../../common/sexp.rkt")

;; ---------------------------------------------------------------------------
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
(define (ast-call-ptr src type target rands) (ast-call src type target rands))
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
    [(prim) (filter ast? (ast-ref e 1))]
    [(addr-of read) '()]
    [(make) (map cdr (ast-ref e 1))]
    [(array-of vector-literal) (ast-ref e 1)]
    [else (error 'rt-datum "unknown ast tag in ast-child-exprs: ~a" tag)]))

(define (ast-child-places e)
  (define tag (ast-tag e))
  (case tag
    [(set addr-of read) (list (ast-ref e 0))]
    [(literal var define-var if when while return block let call
       lambda-ptr prim make zero array-of vector-literal asm)
     '()]
    [else (error 'rt-datum "unknown ast tag in ast-child-places: ~a" tag)]))

(define (let-binding? x) (tagged-list? x 'binding))
(define (make-let-binding key type init [src #f]) (list 'binding key type init src))
(define (binding-key b) (list-ref b 1))
(define (binding-type b) (list-ref b 2))
(define (binding-init b) (list-ref b 3))
(define (binding-src b) (list-ref b 4))

;; ---------------------------------------------------------------------------
;; place

(define (place? x) (tagged-list? x 'place))
(define (place-tag p) (list-ref p 1))
(define (place-src p) (list-ref p 2))
(define (place-type p) (list-ref p 3))
(define (place-fields p) (cddddr p))
(define (place-ref p i) (list-ref (place-fields p) i))

(define (place-var src type key) (list 'place 'var src type key))
(define (place-field src type base field-key)
  (list 'place 'field src type base field-key))
(define (place-index src type base index)
  (list 'place 'index src type base index))
(define (place-deref src type ptr [explicit #f])
  (list 'place 'deref src type ptr explicit))
(define (place-deref-explicit p) (list-ref p 5))

(define (place-base-place p)
  (case (place-tag p)
    [(tagged-field index) (place-ref p 0)]
    [else #f]))

(define (place-child-exprs p)
  (case (place-tag p)
    [(var field) '()]
    [(index) (list (place-ref p 1))]
    [(deref) (list (place-ref p 0))]
    [else (error 'rt-datum "unknown place tag in place-child-exprs: ~a"
                 (place-tag p))]))

;; ---------------------------------------------------------------------------
;; storage plan

(define (storage-plan? x) (tagged-list? x 'storage-plan))
(define (make-storage-plan vregs slots params sret)
  (list 'storage-plan
        (list 'vregs vregs)
        (list 'slots slots)
        (list 'params params)
        (list 'sret sret)))
(define (storage-plan-vregs p) (tagged-field p 'vregs))
(define (storage-plan-slots p) (tagged-field p 'slots))
(define (storage-plan-params p) (tagged-field p 'params))
(define (storage-plan-sret p) (tagged-field p 'sret))

(define (storage-plan-module? x) (tagged-list? x 'storage-plan-module))
(define (make-storage-plan-module entries)
  (list 'storage-plan-module (list 'entries entries)))
(define (storage-plan-module-entries m) (tagged-field m 'entries))

(define (plan-vreg? x) (tagged-list? x 'plan-vreg))
(define (make-plan-vreg id key type kind name)
  (list 'plan-vreg id key type kind name))
(define (plan-vreg-id v) (list-ref v 1))
(define (plan-vreg-key v) (list-ref v 2))
(define (plan-vreg-type v) (list-ref v 3))
(define (plan-vreg-kind v) (list-ref v 4))
(define (plan-vreg-name v) (list-ref v 5))

(define (plan-slot? x) (tagged-list? x 'plan-slot))
(define (make-plan-slot id key kind type name)
  (list 'plan-slot id key kind type name))
(define (plan-slot-id s) (list-ref s 1))
(define (plan-slot-key s) (list-ref s 2))
(define (plan-slot-kind s) (list-ref s 3))
(define (plan-slot-type s) (list-ref s 4))
(define (plan-slot-name s) (list-ref s 5))

(define (plan-param? x) (tagged-list? x 'plan-param))
(define (make-plan-param index key slot) (list 'plan-param index key slot))
(define (plan-param-index p) (list-ref p 1))
(define (plan-param-key p) (list-ref p 2))
(define (plan-param-slot p) (list-ref p 3))

;; ---------------------------------------------------------------------------
;; declarations

(define (rt-module? x) (tagged-list? x 'rt-module))
(define (make-rt-module path globals funs)
  (list 'rt-module
        (list 'path path)
        (list 'globals globals)
        (list 'funs funs)))
(define (rt-module-path m) (tagged-field m 'path))
(define (rt-module-globals m) (tagged-field m 'globals))
(define (rt-module-funs m) (tagged-field m 'funs))

(define (rt-global? x) (tagged-list? x 'rt-global))
(define (make-rt-global key label type init)
  (list 'rt-global key label type init))
(define (rt-global-key g) (list-ref g 1))
(define (rt-global-label g) (list-ref g 2))
(define (rt-global-type g) (list-ref g 3))
(define (rt-global-init g) (list-ref g 4))

(define (rt-declarations? x) (tagged-list? x 'rt-declarations))
(define (make-rt-declarations path funs globals
                              [structs '()] [types '()]
                              [exports '()] [imports '()])
  (list 'rt-declarations
        (list 'path path)
        (list 'types types)
        (list 'funs funs)
        (list 'globals globals)
        (list 'structs structs)
        (list 'exports exports)
        (list 'imports imports)))
(define (rt-declarations-path d) (tagged-field d 'path))
(define (rt-declarations-types d) (tagged-field d 'types))
(define (rt-declarations-funs d) (tagged-field d 'funs))
(define (rt-declarations-globals d) (tagged-field d 'globals))
(define (rt-declarations-structs d) (tagged-field d 'structs))
(define (rt-declarations-exports d) (tagged-field d 'exports))
(define (rt-declarations-imports d) (tagged-field d 'imports))

(define (type-decl? x) (tagged-list? x 'type-decl))
(define (make-type-decl key name type) (list 'type-decl key name type))
(define (type-decl-key d) (list-ref d 1))
(define (type-decl-name d) (list-ref d 2))
(define (type-decl-type d) (list-ref d 3))

(define (export-decl? x) (tagged-list? x 'export))
(define (make-export-decl name space key) (list 'export name space key))
(define (export-decl-name e) (list-ref e 1))
(define (export-decl-space e) (list-ref e 2))
(define (export-decl-key e) (list-ref e 3))

(define (import-decl? x) (tagged-list? x 'import))
(define (make-import-decl name space key) (list 'import name space key))
(define (import-decl-name i) (list-ref i 1))
(define (import-decl-space i) (list-ref i 2))
(define (import-decl-key i) (list-ref i 3))

;; Resolved value/type imports passed from the module-program projection into
;; declare.  Each binding is `(local-name space key payload source-path
;; export-name)`; the declaration lists are the provider declarations needed by
;; parse/check/lower (and re-export).
(define (rt-imports? x) (tagged-list? x 'rt-imports))
(define (make-rt-imports bindings funs globals types structs)
  (list 'rt-imports
        (list 'bindings bindings)
        (list 'funs funs)
        (list 'globals globals)
        (list 'types types)
        (list 'structs structs)))
(define (rt-imports-bindings i) (tagged-field i 'bindings))
(define (rt-imports-funs i) (tagged-field i 'funs))
(define (rt-imports-globals i) (tagged-field i 'globals))
(define (rt-imports-types i) (tagged-field i 'types))
(define (rt-imports-structs i) (tagged-field i 'structs))

(define (fun-decl? x) (tagged-list? x 'fun-decl))
(define (make-fun-decl key label ret param-types)
  (list 'fun-decl key label ret param-types))
(define (fun-decl-key f) (list-ref f 1))
(define (fun-decl-label f) (list-ref f 2))
(define (fun-decl-ret f) (list-ref f 3))
(define (fun-decl-param-types f) (list-ref f 4))

(define (entry-function? x)
  (and (pair? x) (eq? (car x) 'entry-function) (= 3 (length x))))
(define (make-entry-function key label) (list 'entry-function key label))
(define (entry-function-key e) (list-ref e 1))
(define (entry-function-label e) (list-ref e 2))

(define (global-decl? x) (tagged-list? x 'global-decl))
(define (make-global-decl key label type)
  (list 'global-decl key label type))
(define (global-decl-key g) (list-ref g 1))
(define (global-decl-label g) (list-ref g 2))
(define (global-decl-type g) (list-ref g 3))

(define (struct-decl? x) (tagged-list? x 'struct-decl))
(define (make-struct-decl key size align fields)
  (list 'struct-decl key size align fields))
(define (struct-decl-key s) (list-ref s 1))
(define (struct-decl-size s) (list-ref s 2))
(define (struct-decl-align s) (list-ref s 3))
(define (struct-decl-fields s) (list-ref s 4))

(define (decl-fun d key)
  (findf (lambda (f) (equal? key (fun-decl-key f)))
         (rt-declarations-funs d)))

(define (decl-global d key)
  (findf (lambda (g) (equal? key (global-decl-key g)))
         (rt-declarations-globals d)))

(define (decl-struct d key)
  (findf (lambda (s) (equal? key (struct-decl-key s)))
         (rt-declarations-structs d)))

(define (struct-field-offset s field-key)
  (define p (findf (lambda (f) (equal? field-key (car f)))
                   (struct-decl-fields s)))
  (and p (cadr p)))
