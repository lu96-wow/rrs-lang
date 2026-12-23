#lang racket/base

;; rt raw AST: produced by parse.rkt before type checking.
;;
;; Nodes carry source locations (`loc`) and stable binding/local IDs, but no
;; inferred operation types.  Field references keep a field-name here; check.rkt
;; resolves the owning struct type and converts to field-id.  The raw AST is
;; data-only and never encodes semantics in printed datum forms.

(provide
 (struct-out raw-program)
 (struct-out raw-module)
 (struct-out raw-module-export)
 (struct-out raw-global)
 (struct-out raw-function)
 (struct-out raw-param)
 (struct-out raw-int)
 (struct-out raw-bool)
 (struct-out raw-void)
 (struct-out raw-var)
 (struct-out raw-define-var)
 (struct-out raw-set)
 (struct-out raw-if)
 (struct-out raw-when)
 (struct-out raw-while)
 (struct-out raw-block)
 (struct-out raw-let)
 (struct-out raw-let-binding)
 (struct-out raw-return)
 (struct-out raw-call)
 (struct-out raw-call-ptr)
 (struct-out raw-lambda-ptr-ref)
 (struct-out raw-prim)
 (struct-out raw-expr-operand)
 (struct-out raw-type-operand)
 (struct-out raw-field-operand)
 (struct-out raw-read)
 (struct-out raw-addr-of)
 (struct-out raw-place-var)
 (struct-out raw-place-field)
 (struct-out raw-place-index)
 (struct-out raw-place-deref)
 (struct-out raw-make)
 (struct-out raw-field-init)
 (struct-out raw-zero)
 (struct-out raw-array-of)
 (struct-out raw-asm)
 (struct-out raw-asm-in)
 (struct-out raw-asm-out)
 (struct-out raw-asm-inout)
 (struct-out raw-asm-temp)
 (struct-out raw-asm-fixed-reg)
 (struct-out raw-asm-instr)
 raw-place?
 raw-operand?
 raw-operand-expr
 raw-asm-binding?
 raw-place->datum
 raw-expr->datum
 raw-program->datum)

(require racket/list
         racket/vector
         "../../common/api.rkt"
         "types.rkt"
         "declarations.rkt")

;; ---------------------------------------------------------------------------
;; program / declarations

(struct raw-program (entry-module entry-function modules) #:transparent)
(struct raw-module (path init-label globals functions exports dependencies)
  #:transparent)
(struct raw-module-export (name id kind) #:transparent)
(struct raw-global (id source-name binding-id type init init-kind loc)
  #:transparent)
(struct raw-function (id source-name binding-id params ret body loc)
  #:transparent)
(struct raw-param (index id name type loc) #:transparent)

;; ---------------------------------------------------------------------------
;; expressions

(struct raw-int (value loc) #:transparent)
(struct raw-bool (value loc) #:transparent)
(struct raw-void (loc) #:transparent)

;; `ref` is either an exact integer local-id or a binding-id global ref.
(struct raw-var (ref name loc) #:transparent)

(struct raw-define-var (id name type init loc) #:transparent)
(struct raw-set (place rhs loc) #:transparent)
(struct raw-if (test then else loc) #:transparent)
(struct raw-when (test body loc) #:transparent)       ; body is raw-block
(struct raw-while (test body loc) #:transparent)      ; body is raw-block
(struct raw-block (exprs loc) #:transparent)          ; exprs is vector
(struct raw-let (bindings body loc) #:transparent)    ; bindings vector; body raw-block
(struct raw-let-binding (id name type init loc) #:transparent)
(struct raw-return (value loc) #:transparent)         ; value #f or expression
(struct raw-call (callee args ret loc) #:transparent) ; callee binding-id
(struct raw-call-ptr (target args loc) #:transparent)
(struct raw-lambda-ptr-ref (function-id loc) #:transparent)

(struct raw-prim (op operands loc) #:transparent)
(struct raw-expr-operand (expr) #:transparent)
(struct raw-type-operand (type) #:transparent)
(struct raw-field-operand (owner-type name) #:transparent)

;; ---------------------------------------------------------------------------
;; places and aggregate construction

(struct raw-read (place loc) #:transparent)
(struct raw-addr-of (place loc) #:transparent)

(struct raw-place-var (ref name loc) #:transparent)
(struct raw-place-field (base field-name loc) #:transparent)
(struct raw-place-index (base index loc) #:transparent)
(struct raw-place-deref (ptr-expr explicit-type raw? loc) #:transparent)

(struct raw-make (type-id fields loc) #:transparent)
(struct raw-field-init (name expr loc) #:transparent)
(struct raw-zero (type loc) #:transparent)
(struct raw-array-of (elem-type elems loc) #:transparent)

;; ---------------------------------------------------------------------------
;; inline asm

(struct raw-asm (bindings fixed-regs effects instrs loc) #:transparent)
(struct raw-asm-in (ref name type asm-name loc) #:transparent)
(struct raw-asm-out (ref name type asm-name loc) #:transparent)
(struct raw-asm-inout (ref name type asm-name loc) #:transparent)
(struct raw-asm-temp (name type asm-name loc) #:transparent)
(struct raw-asm-fixed-reg (asm-name preg loc) #:transparent)
(struct raw-asm-instr (op operands loc) #:transparent) ; operands vector of datums

(define (raw-place? x)
  (or (raw-place-var? x)
      (raw-place-field? x)
      (raw-place-index? x)
      (raw-place-deref? x)))

(define (raw-operand? x)
  (or (raw-expr-operand? x)
      (raw-type-operand? x)
      (raw-field-operand? x)))

(define (raw-operand-expr x)
  (and (raw-expr-operand? x) (raw-expr-operand-expr x)))

(define (raw-asm-binding? x)
  (or (raw-asm-in? x)
      (raw-asm-out? x)
      (raw-asm-inout? x)
      (raw-asm-temp? x)))

;; ---------------------------------------------------------------------------
;; printable views (dump/debug only; never consumed by passes)

(define (loc-datum loc)
  (and loc (list 'srcloc (srcloc-source loc) (srcloc-start loc) (srcloc-end loc))))

(define (ref-datum ref)
  (cond
    [(exact-integer? ref) ref]
    [(binding-id? ref) (binding-id->symbol ref)]
    [else ref]))

(define (place->datum p)
  (cond
    [(raw-place-var? p) (list 'place-var (ref-datum (raw-place-var-ref p))
                              (raw-place-var-name p))]
    [(raw-place-field? p) (list 'place-field (place->datum (raw-place-field-base p))
                                (raw-place-field-field-name p))]
    [(raw-place-index? p) (list 'place-index (place->datum (raw-place-index-base p))
                                (raw-expr->datum (raw-place-index-index p)))]
    [(raw-place-deref? p)
     (list 'place-deref
           (raw-place-deref-raw? p)
           (and (raw-place-deref-explicit-type p)
                (rt-type->datum (raw-place-deref-explicit-type p)))
           (raw-expr->datum (raw-place-deref-ptr-expr p)))]
    [else p]))

(define (raw-place->datum p) (place->datum p))

(define (operand-datum op)
  (cond
    [(raw-expr-operand? op) (raw-expr->datum (raw-expr-operand-expr op))]
    [(raw-type-operand? op) (list 'type (rt-type->datum (raw-type-operand-type op)))]
    [(raw-field-operand? op)
     (list 'field (rt-type->datum (raw-field-operand-owner-type op))
           (raw-field-operand-name op))]
    [else op]))

(define (exprs-datum xs)
  (for/list ([e (in-vector xs)]) (raw-expr->datum e)))

(define (raw-expr->datum e)
  (cond
    [(raw-int? e) (list 'int (raw-int-value e))]
    [(raw-bool? e) (list 'bool (raw-bool-value e))]
    [(raw-void? e) (list 'void)]
    [(raw-var? e) (list 'var (ref-datum (raw-var-ref e)) (raw-var-name e))]
    [(raw-define-var? e)
     (list 'define-var (raw-define-var-id e) (raw-define-var-name e)
           (rt-type->datum (raw-define-var-type e))
           (and (raw-define-var-init e) (raw-expr->datum (raw-define-var-init e))))]
    [(raw-set? e)
     (list 'set! (place->datum (raw-set-place e)) (raw-expr->datum (raw-set-rhs e)))]
    [(raw-if? e)
     (list 'if (raw-expr->datum (raw-if-test e))
           (raw-expr->datum (raw-if-then e)) (raw-expr->datum (raw-if-else e)))]
    [(raw-when? e) (list 'when (raw-expr->datum (raw-when-test e))
                         (raw-expr->datum (raw-when-body e)))]
    [(raw-while? e) (list 'while (raw-expr->datum (raw-while-test e))
                          (raw-expr->datum (raw-while-body e)))]
    [(raw-block? e) (list 'block (exprs-datum (raw-block-exprs e)))]
    [(raw-let? e)
     (list 'let
           (for/list ([b (in-vector (raw-let-bindings e))])
             (list (raw-let-binding-id b) (raw-let-binding-name b)
                   (rt-type->datum (raw-let-binding-type b))
                   (raw-expr->datum (raw-let-binding-init b))))
           (raw-expr->datum (raw-let-body e)))]
    [(raw-let-binding? e)
     (list 'binding (raw-let-binding-id e) (raw-let-binding-name e)
           (rt-type->datum (raw-let-binding-type e))
           (raw-expr->datum (raw-let-binding-init e)))]
    [(raw-return? e) (list 'return (and (raw-return-value e)
                                        (raw-expr->datum (raw-return-value e))))]
    [(raw-call? e)
     (list 'call (binding-id->symbol (raw-call-callee e)) (exprs-datum (raw-call-args e))
           (rt-type->datum (raw-call-ret e)))]
    [(raw-call-ptr? e)
     (list 'call-ptr (raw-expr->datum (raw-call-ptr-target e))
           (exprs-datum (raw-call-ptr-args e)))]
    [(raw-lambda-ptr-ref? e)
     (list 'lambda-ptr-ref (binding-id->symbol (raw-lambda-ptr-ref-function-id e)))]
    [(raw-prim? e) (list 'prim (raw-prim-op e)
                         (for/list ([o (in-vector (raw-prim-operands e))])
                           (operand-datum o)))]
    [(raw-read? e) (list 'read (place->datum (raw-read-place e)))]
    [(raw-addr-of? e) (list 'addr-of (place->datum (raw-addr-of-place e)))]
    [(raw-make? e)
     (list 'make (rt-type->datum (struct-type (raw-make-type-id e)))
           (for/list ([f (in-vector (raw-make-fields e))])
             (list (raw-field-init-name f) (raw-expr->datum (raw-field-init-expr f)))))]
    [(raw-zero? e) (list 'zero (rt-type->datum (raw-zero-type e)))]
    [(raw-array-of? e)
     (list 'array-of (rt-type->datum (raw-array-of-elem-type e))
           (exprs-datum (raw-array-of-elems e)))]
    [(raw-asm? e) (list 'asm (vector-length (raw-asm-bindings e))
                        (vector-length (raw-asm-instrs e)))]
    [(raw-place? e) (place->datum e)]
    [else (printable->datum e)]))

(define (raw-program->datum p)
  (define ef (raw-program-entry-function p))
  (list 'raw-program
        (list 'entry-module (module-path->datum (raw-program-entry-module p)))
        (list 'entry-function
              (and ef (if (binding-id? ef) (binding-id->symbol ef) ef)))
        (list 'modules (vector-length (raw-program-modules p)))))
