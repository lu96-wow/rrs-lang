#lang racket/base

;; Language AST records: ID-addressed expression/place graph with typed
;; payload variants.

(provide (struct-out function-ast)
         (struct-out raw-function-ast)
         (struct-out typed-function-ast)
         (struct-out optimized-function-ast)
         (struct-out constness-fact)
         (struct-out raw-init-ast)
         (struct-out ast-node)
         (struct-out place-node)
         (struct-out char-value)
         (struct-out string-value)
         (struct-out bytes-value)
         (struct-out layout-ref-value)
         (struct-out literal-ast)
         (struct-out var-ast)
         (struct-out set-ast)
         (struct-out if-ast)
         (struct-out when-ast)
         (struct-out while-ast)
         (struct-out return-ast)
         (struct-out block-ast)
         (struct-out let-binding)
         (struct-out let-ast)
         (struct-out call-ast)
         (struct-out call-ptr-ast)
         (struct-out lambda-ptr-ast)
         (struct-out prim-ast)
         (struct-out prim-expr-operand)
         (struct-out prim-type-operand)
         (struct-out prim-field-operand)
         (struct-out define-var-ast)
         (struct-out asm-ast)
         (struct-out asm-binding)
         (struct-out make-ast)
         (struct-out zero-ast)
         (struct-out array-ast)
         (struct-out vector-ast)
         (struct-out addr-of-ast)
         (struct-out read-ast)
         (struct-out place-var)
         (struct-out place-field)
         (struct-out place-index)
         (struct-out place-deref)
         make-function-ast make-raw-function-ast make-typed-function-ast
         make-optimized-function-ast make-constness-fact make-raw-init-ast
         make-ast-node make-place-node
         make-char-value make-string-value make-bytes-value make-layout-ref-value
         make-literal-ast make-var-ast make-set-ast make-if-ast make-when-ast
         make-while-ast make-return-ast make-block-ast make-let-binding
         make-let-ast make-call-ast make-call-ptr-ast make-lambda-ptr-ast
         make-prim-ast make-prim-expr-operand make-prim-type-operand
         make-prim-field-operand make-define-var-ast make-asm-ast
         make-asm-binding make-make-ast make-zero-ast make-array-ast
         make-vector-ast make-addr-of-ast make-read-ast
         make-place-var make-place-field make-place-index make-place-deref
         ast-node-children ast-node-child-places
         place-node-child-exprs place-node-base-place
         ast-ref->datum)

(require racket/list
         "info/api.rkt"
         "types.rkt"
         "ir.rkt")

(struct function-ast
  (function-id formals ret-type body nodes places srcloc origin)
  #:transparent)
(struct raw-function-ast (ast) #:transparent)
(struct typed-function-ast (ast) #:transparent)
(struct optimized-function-ast (ast) #:transparent)
(struct constness-fact (constant? value) #:transparent)
(struct raw-init-ast (global-id ast) #:transparent)

(struct ast-node
  (id tag srcloc origin type payload) #:transparent)
(struct place-node
  (id tag srcloc origin type payload) #:transparent)

(struct char-value (codepoint) #:transparent)
(struct string-value (bytes) #:transparent)
(struct bytes-value (bytes) #:transparent)
(struct layout-ref-value (name kind) #:transparent)

(struct literal-ast (datum) #:transparent)
(struct var-ast (ref) #:transparent)
(struct set-ast (place value) #:transparent)
(struct if-ast (test then else) #:transparent)
(struct when-ast (test body) #:transparent)
(struct while-ast (test body) #:transparent)
(struct return-ast (value) #:transparent)
(struct block-ast (expr-ids) #:transparent)
(struct let-binding (local-id type init srcloc) #:transparent)
(struct let-ast (bindings body) #:transparent)
(struct call-ast (callee arg-ids) #:transparent)
(struct call-ptr-ast (target arg-ids) #:transparent)
(struct lambda-ptr-ast (target) #:transparent)
(struct prim-ast (prim-name operands) #:transparent)
(struct prim-expr-operand (ast-id) #:transparent)
(struct prim-type-operand (type) #:transparent)
(struct prim-field-operand (field-key) #:transparent)
(struct define-var-ast (local-id type init) #:transparent)
(struct asm-ast (bindings fixed effects instrs) #:transparent)
(struct asm-binding (name mode ref type srcloc) #:transparent)
(struct make-ast (struct-type-id field-pairs) #:transparent)
(struct zero-ast (target-type) #:transparent)
(struct array-ast (elem-type elem-ids) #:transparent)
(struct vector-ast (elem-type elem-ids) #:transparent)
(struct addr-of-ast (place-id) #:transparent)
(struct read-ast (place-id) #:transparent)

(struct place-var (ref) #:transparent)
(struct place-field (base field-id) #:transparent)
(struct place-index (base index) #:transparent)
(struct place-deref (ptr explicit) #:transparent)

(define (make-function-ast fid formals ret body nodes places loc origin)
  (function-ast fid formals ret body nodes places loc origin))
(define (make-raw-function-ast ast) (raw-function-ast ast))
(define (make-typed-function-ast ast) (typed-function-ast ast))
(define (make-optimized-function-ast ast) (optimized-function-ast ast))
(define (make-constness-fact constant? value) (constness-fact constant? value))
(define (make-raw-init-ast gid ast) (raw-init-ast gid ast))
(define (make-ast-node id tag loc origin type payload)
  (ast-node id tag loc origin type payload))
(define (make-place-node id tag loc origin type payload)
  (place-node id tag loc origin type payload))
(define (make-char-value cp) (char-value cp))
(define (make-string-value b) (string-value b))
(define (make-bytes-value b) (bytes-value b))
(define (make-layout-ref-value name kind) (layout-ref-value name kind))
(define (make-literal-ast d) (literal-ast d))
(define (make-var-ast ref) (var-ast ref))
(define (make-set-ast p v) (set-ast p v))
(define (make-if-ast t a b) (if-ast t a b))
(define (make-when-ast t b) (when-ast t b))
(define (make-while-ast t b) (while-ast t b))
(define (make-return-ast v) (return-ast v))
(define (make-block-ast ids) (block-ast ids))
(define (make-let-binding lid type init loc) (let-binding lid type init loc))
(define (make-let-ast bindings body) (let-ast bindings body))
(define (make-call-ast callee args) (call-ast callee args))
(define (make-call-ptr-ast target args) (call-ptr-ast target args))
(define (make-lambda-ptr-ast target) (lambda-ptr-ast target))
(define (make-prim-ast name operands) (prim-ast name operands))
(define (make-prim-expr-operand id) (prim-expr-operand id))
(define (make-prim-type-operand t) (prim-type-operand t))
(define (make-prim-field-operand fk) (prim-field-operand fk))
(define (make-define-var-ast lid type init) (define-var-ast lid type init))
(define (make-asm-ast binds fixed effects instrs)
  (asm-ast binds fixed effects instrs))
(define (make-asm-binding name mode ref type loc)
  (asm-binding name mode ref type loc))
(define (make-make-ast tid pairs) (make-ast tid pairs))
(define (make-zero-ast t) (zero-ast t))
(define (make-array-ast elem-type ids) (array-ast elem-type ids))
(define (make-vector-ast elem-type ids) (vector-ast elem-type ids))
(define (make-addr-of-ast pid) (addr-of-ast pid))
(define (make-read-ast pid) (read-ast pid))
(define (make-place-var ref) (place-var ref))
(define (make-place-field base fid) (place-field base fid))
(define (make-place-index base idx) (place-index base idx))
(define (make-place-deref ptr explicit) (place-deref ptr explicit))

(define (ast-ref->datum r)
  (cond
    [(symbol-id? r) (symbol-id->datum r)]
    [(local-id? r) (local-id->datum r)]
    [else r]))

(define (ast-node-children n)
  (define p (ast-node-payload n))
  (cond
    [(literal-ast? p) '()]
    [(var-ast? p) '()]
    [(set-ast? p) (list (set-ast-value p))]
    [(if-ast? p) (list (if-ast-test p) (if-ast-then p) (if-ast-else p))]
    [(when-ast? p) (list (when-ast-test p) (when-ast-body p))]
    [(while-ast? p) (list (while-ast-test p) (while-ast-body p))]
    [(return-ast? p) (if (return-ast-value p) (list (return-ast-value p)) '())]
    [(block-ast? p) (block-ast-expr-ids p)]
    [(let-ast? p)
     (append (for/list ([b (in-list (let-ast-bindings p))])
               (let-binding-init b))
             (list (let-ast-body p)))]
    [(call-ast? p) (call-ast-arg-ids p)]
    [(call-ptr-ast? p) (cons (call-ptr-ast-target p) (call-ptr-ast-arg-ids p))]
    [(lambda-ptr-ast? p) '()]
    [(prim-ast? p)
     (for/list ([o (in-list (prim-ast-operands p))] #:when (prim-expr-operand? o))
       (prim-expr-operand-ast-id o))]
    [(define-var-ast? p)
     (if (define-var-ast-init p) (list (define-var-ast-init p)) '())]
    [(make-ast? p) (map cdr (make-ast-field-pairs p))]
    [(zero-ast? p) '()]
    [(array-ast? p) (array-ast-elem-ids p)]
    [(vector-ast? p) (vector-ast-elem-ids p)]
    [(addr-of-ast? p) '()]
    [(read-ast? p) '()]
    [(asm-ast? p) '()]
    [else '()]))

(define (ast-node-child-places n)
  (define p (ast-node-payload n))
  (cond
    [(set-ast? p) (list (set-ast-place p))]
    [(addr-of-ast? p) (list (addr-of-ast-place-id p))]
    [(read-ast? p) (list (read-ast-place-id p))]
    [else '()]))

(define (place-node-base-place n)
  (define p (place-node-payload n))
  (cond
    [(place-field? p) (place-field-base p)]
    [(place-index? p) (place-index-base p)]
    [else #f]))

(define (place-node-child-exprs n)
  (define p (place-node-payload n))
  (cond
    [(place-index? p) (list (place-index-index p))]
    [(place-deref? p) (list (place-deref-ptr p))]
    [else '()]))
