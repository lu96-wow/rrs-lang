#lang racket/base

;; rt typed AST: immutable, fully type-annotated struct variants.
;;
;; Raw syntax lives in raw-ast.rkt and is converted by check.rkt.  Every node
;; here has a resolved type; integer ivars are gone.  Fields are resolved to
;; field-id and places carry their place type.

(provide
 (struct-out rt-program)
 (struct-out rt-module)
 (struct-out rt-module-export)
 (struct-out rt-global)
 (struct-out rt-function)
 (struct-out rt-param)
 (struct-out rt-int)
 (struct-out rt-bool)
 (struct-out rt-void)
 (struct-out rt-var)
 (struct-out rt-define-var)
 (struct-out rt-set)
 (struct-out rt-if)
 (struct-out rt-when)
 (struct-out rt-while)
 (struct-out rt-block)
 (struct-out rt-let)
 (struct-out rt-let-binding)
 (struct-out rt-return)
 (struct-out rt-call)
 (struct-out rt-call-ptr)
 (struct-out rt-lambda-ptr-ref)
 (struct-out rt-prim)
 (struct-out rt-expr-operand)
 (struct-out rt-type-operand)
 (struct-out rt-field-operand)
 (struct-out rt-read)
 (struct-out rt-addr-of)
 (struct-out rt-place-var)
 (struct-out rt-place-field)
 (struct-out rt-place-index)
 (struct-out rt-place-deref)
 (struct-out rt-make)
 (struct-out rt-field-init)
 (struct-out rt-zero)
 (struct-out rt-array-of)
 (struct-out rt-asm)
 (struct-out rt-asm-in)
 (struct-out rt-asm-out)
 (struct-out rt-asm-inout)
 (struct-out rt-asm-temp)
 (struct-out rt-asm-fixed-reg)
 (struct-out rt-asm-instr)
 rt-place?
 rt-operand?
 rt-expr->datum
 rt-place->datum
 rt-program->datum)

(require racket/list
         racket/vector
         "../../common/api.rkt"
         "types.rkt"
         "declarations.rkt")

;; ---------------------------------------------------------------------------
;; program / declarations

(struct rt-program (entry-module entry-function modules) #:transparent)
(struct rt-module (path init-label globals functions exports dependencies)
  #:transparent)
(struct rt-module-export (name id kind) #:transparent)
(struct rt-global (id source-name binding-id type init init-kind loc)
  #:transparent)
(struct rt-function (id source-name binding-id params ret body loc)
  #:transparent)
(struct rt-param (index id name type loc) #:transparent)

;; ---------------------------------------------------------------------------
;; expressions

(struct rt-int (value type loc) #:transparent)
(struct rt-bool (value loc) #:transparent)
(struct rt-void (loc) #:transparent)
(struct rt-var (ref name type loc) #:transparent)

(struct rt-define-var (id name type init loc) #:transparent)
(struct rt-set (place rhs place-type loc) #:transparent)
(struct rt-if (test then else type loc) #:transparent)
(struct rt-when (test body loc) #:transparent)
(struct rt-while (test body type loc) #:transparent)
(struct rt-block (exprs type loc) #:transparent)
(struct rt-let (bindings body type loc) #:transparent)
(struct rt-let-binding (id name type init loc) #:transparent)
(struct rt-return (value loc) #:transparent)
(struct rt-call (callee args ret loc) #:transparent)
(struct rt-call-ptr (target args ret loc) #:transparent)
(struct rt-lambda-ptr-ref (function-id type loc) #:transparent)

(struct rt-prim (op type operands loc) #:transparent)
(struct rt-expr-operand (expr) #:transparent)
(struct rt-type-operand (type) #:transparent)
(struct rt-field-operand (field-id owner-type name) #:transparent)

;; ---------------------------------------------------------------------------
;; places and aggregate construction

(struct rt-read (place type loc) #:transparent)
(struct rt-addr-of (place type loc) #:transparent)

(struct rt-place-var (ref name type loc) #:transparent)
(struct rt-place-field (base field-id name type loc) #:transparent)
(struct rt-place-index (base index elem-type loc) #:transparent)
(struct rt-place-deref (ptr-expr raw? type loc) #:transparent)

(struct rt-make (type-id fields type loc) #:transparent)
(struct rt-field-init (field-id name expr loc) #:transparent)
(struct rt-zero (type loc) #:transparent)
(struct rt-array-of (elem-type elems type loc) #:transparent)

;; ---------------------------------------------------------------------------
;; inline asm

(struct rt-asm (bindings fixed-regs effects instrs loc) #:transparent)
(struct rt-asm-in (ref name type asm-name loc) #:transparent)
(struct rt-asm-out (ref name type asm-name loc) #:transparent)
(struct rt-asm-inout (ref name type asm-name loc) #:transparent)
(struct rt-asm-temp (name type asm-name loc) #:transparent)
(struct rt-asm-fixed-reg (asm-name preg loc) #:transparent)
(struct rt-asm-instr (op operands loc) #:transparent)

(define (rt-place? x)
  (or (rt-place-var? x)
      (rt-place-field? x)
      (rt-place-index? x)
      (rt-place-deref? x)))

(define (rt-operand? x)
  (or (rt-expr-operand? x)
      (rt-type-operand? x)
      (rt-field-operand? x)))

;; ---------------------------------------------------------------------------
;; printable views (dump/debug only)

(define (ref-datum ref)
  (cond
    [(exact-integer? ref) ref]
    [(binding-id? ref) (binding-id->symbol ref)]
    [else ref]))

(define (place->datum p)
  (cond
    [(rt-place-var? p)
     (list 'place-var (ref-datum (rt-place-var-ref p))
           (rt-place-var-name p) (rt-type->datum (rt-place-var-type p)))]
    [(rt-place-field? p)
     (list 'place-field (place->datum (rt-place-field-base p))
           (rt-type->datum (rt-place-field-type p)))]
    [(rt-place-index? p)
     (list 'place-index (place->datum (rt-place-index-base p))
           (rt-expr->datum (rt-place-index-index p))
           (rt-type->datum (rt-place-index-elem-type p)))]
    [(rt-place-deref? p)
     (list 'place-deref (rt-place-deref-raw? p)
           (rt-type->datum (rt-place-deref-type p))
           (rt-expr->datum (rt-place-deref-ptr-expr p)))]
    [else p]))

(define (rt-place->datum p) (place->datum p))

(define (operand-datum op)
  (cond
    [(rt-expr-operand? op) (rt-expr->datum (rt-expr-operand-expr op))]
    [(rt-type-operand? op) (list 'type (rt-type->datum (rt-type-operand-type op)))]
    [(rt-field-operand? op)
     (list 'field (rt-field-operand-name op)
           (rt-type->datum (rt-field-operand-owner-type op)))]
    [else op]))

(define (exprs-datum xs)
  (for/list ([e (in-vector xs)]) (rt-expr->datum e)))

(define (rt-expr->datum e)
  (cond
    [(rt-int? e) (list 'int (rt-int-value e) (rt-type->datum (rt-int-type e)))]
    [(rt-bool? e) (list 'bool (rt-bool-value e))]
    [(rt-void? e) (list 'void)]
    [(rt-var? e) (list 'var (ref-datum (rt-var-ref e)) (rt-var-name e)
                       (rt-type->datum (rt-var-type e)))]
    [(rt-define-var? e)
     (list 'define-var (rt-define-var-id e) (rt-define-var-name e)
           (rt-type->datum (rt-define-var-type e))
           (and (rt-define-var-init e) (rt-expr->datum (rt-define-var-init e))))]
    [(rt-set? e)
     (list 'set! (place->datum (rt-set-place e))
           (rt-expr->datum (rt-set-rhs e)) (rt-type->datum (rt-set-place-type e)))]
    [(rt-if? e)
     (list 'if (rt-expr->datum (rt-if-test e)) (rt-expr->datum (rt-if-then e))
           (rt-expr->datum (rt-if-else e)) (rt-type->datum (rt-if-type e)))]
    [(rt-when? e) (list 'when (rt-expr->datum (rt-when-test e))
                        (rt-expr->datum (rt-when-body e)))]
    [(rt-while? e) (list 'while (rt-expr->datum (rt-while-test e))
                         (rt-expr->datum (rt-while-body e))
                         (rt-type->datum (rt-while-type e)))]
    [(rt-block? e) (list 'block (exprs-datum (rt-block-exprs e))
                         (rt-type->datum (rt-block-type e)))]
    [(rt-let? e)
     (list 'let
           (for/list ([b (in-vector (rt-let-bindings e))])
             (list (rt-let-binding-id b) (rt-let-binding-name b)
                   (rt-type->datum (rt-let-binding-type b))
                   (rt-expr->datum (rt-let-binding-init b))))
           (rt-expr->datum (rt-let-body e))
           (rt-type->datum (rt-let-type e)))]
    [(rt-let-binding? e)
     (list 'binding (rt-let-binding-id e) (rt-let-binding-name e)
           (rt-type->datum (rt-let-binding-type e))
           (rt-expr->datum (rt-let-binding-init e)))]
    [(rt-return? e) (list 'return (and (rt-return-value e)
                                       (rt-expr->datum (rt-return-value e))))]
    [(rt-call? e) (list 'call (binding-id->symbol (rt-call-callee e))
                        (exprs-datum (rt-call-args e))
                        (rt-type->datum (rt-call-ret e)))]
    [(rt-call-ptr? e) (list 'call-ptr (rt-expr->datum (rt-call-ptr-target e))
                            (exprs-datum (rt-call-ptr-args e))
                            (rt-type->datum (rt-call-ptr-ret e)))]
    [(rt-lambda-ptr-ref? e)
     (list 'lambda-ptr-ref (binding-id->symbol (rt-lambda-ptr-ref-function-id e))
           (rt-type->datum (rt-lambda-ptr-ref-type e)))]
    [(rt-prim? e) (list 'prim (rt-prim-op e) (rt-type->datum (rt-prim-type e))
                        (for/list ([o (in-vector (rt-prim-operands e))])
                          (operand-datum o)))]
    [(rt-read? e) (list 'read (place->datum (rt-read-place e))
                        (rt-type->datum (rt-read-type e)))]
    [(rt-addr-of? e) (list 'addr-of (place->datum (rt-addr-of-place e))
                           (rt-type->datum (rt-addr-of-type e)))]
    [(rt-make? e)
     (list 'make (rt-type->datum (struct-type (rt-make-type-id e)))
           (for/list ([f (in-vector (rt-make-fields e))])
             (list (rt-field-init-name f) (rt-expr->datum (rt-field-init-expr f))))
           (rt-type->datum (rt-make-type e)))]
    [(rt-zero? e) (list 'zero (rt-type->datum (rt-zero-type e)))]
    [(rt-array-of? e)
     (list 'array-of (rt-type->datum (rt-array-of-elem-type e))
           (exprs-datum (rt-array-of-elems e))
           (rt-type->datum (rt-array-of-type e)))]
    [(rt-asm? e) (list 'asm (vector-length (rt-asm-bindings e))
                       (vector-length (rt-asm-instrs e)))]
    [(rt-place? e) (place->datum e)]
    [else (printable->datum e)]))

(define (rt-program->datum p)
  (list 'rt-program
        (list 'entry-module (module-path->datum (rt-program-entry-module p)))
        (list 'entry-function (and (rt-program-entry-function p)
                                   (if (binding-id? (rt-program-entry-function p))
                                       (binding-id->symbol (rt-program-entry-function p))
                                       (rt-program-entry-function p))))
        (list 'modules (vector-length (rt-program-modules p)))))
