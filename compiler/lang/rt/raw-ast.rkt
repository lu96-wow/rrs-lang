#lang racket/base

;; rt raw AST: produced by parse.rkt before type checking.
;;
;; Raw nodes carry no inferred operation types: integer literals are untyped
;; constants and `raw-prim` only records its operator and operands.  check.rkt
;; consumes this shape and returns the immutable typed AST in ast.rkt.

(provide
 (struct-out raw-program)
 (struct-out raw-module)
 (struct-out raw-global)
 (struct-out raw-function)
 (struct-out raw-param)
 (struct-out raw-int)
 (struct-out raw-bool)
 (struct-out raw-char)
 (struct-out raw-string)
 (struct-out raw-bytes)
 (struct-out raw-vector)
 (struct-out raw-void)
 (struct-out raw-var)
 (struct-out raw-prim)
 (struct-out raw-call)
 (struct-out raw-if)
 (struct-out raw-when)
 (struct-out raw-while)
 (struct-out raw-begin)
 (struct-out raw-let)
 (struct-out raw-let-binding)
 (struct-out raw-set!)
 (struct-out raw-return)
 (struct-out raw-global-ref)
 (struct-out raw-global-set!)
 raw-program->datum raw-module->datum raw-global->datum
 raw-function->datum raw-expr->datum)

(require racket/vector
         "../../common/api.rkt"
         "types.rkt")

(struct raw-program (entry functions globals modules)
  #:property prop:printable
  (lambda (self) (raw-program->datum self)))
(struct raw-module (path init-name globals)
  #:property prop:printable
  (lambda (self) (raw-module->datum self)))
(struct raw-global (name type init)
  #:property prop:printable
  (lambda (self) (raw-global->datum self)))
(struct raw-function (name params ret body)
  #:property prop:printable
  (lambda (self) (raw-function->datum self)))
(struct raw-param (type id name)
  #:property prop:printable
  (lambda (self) (list 'raw-param (rt-type->datum (raw-param-type self)) (raw-param-id self)
                       (raw-param-name self))))

(struct raw-int (value)
  #:property prop:printable
  (lambda (self) (raw-expr->datum self)))
(struct raw-bool (value)
  #:property prop:printable
  (lambda (self) (raw-expr->datum self)))
(struct raw-char (code)
  #:property prop:printable
  (lambda (self) (raw-expr->datum self)))
(struct raw-string (bytes)
  #:property prop:printable
  (lambda (self) (raw-expr->datum self)))
(struct raw-bytes (bytes)
  #:property prop:printable
  (lambda (self) (raw-expr->datum self)))
(struct raw-vector (exprs)
  #:property prop:printable
  (lambda (self) (raw-expr->datum self)))
(struct raw-void ()
  #:property prop:printable
  (lambda (self) (raw-expr->datum self)))
(struct raw-var (id name type)
  #:property prop:printable
  (lambda (self) (raw-expr->datum self)))
(struct raw-prim (op args)
  #:property prop:printable
  (lambda (self) (raw-expr->datum self)))
(struct raw-call (callee args ret)
  #:property prop:printable
  (lambda (self) (raw-expr->datum self)))
(struct raw-if (test then alt)
  #:property prop:printable
  (lambda (self) (raw-expr->datum self)))
(struct raw-when (test body)
  #:property prop:printable
  (lambda (self) (raw-expr->datum self)))
(struct raw-while (test body)
  #:property prop:printable
  (lambda (self) (raw-expr->datum self)))
(struct raw-begin (exprs)
  #:property prop:printable
  (lambda (self) (raw-expr->datum self)))
(struct raw-let (bindings body)
  #:property prop:printable
  (lambda (self) (raw-expr->datum self)))
(struct raw-let-binding (id name type init)
  #:property prop:printable
  (lambda (self) (raw-expr->datum self)))
(struct raw-set! (id name rhs type)
  #:property prop:printable
  (lambda (self) (raw-expr->datum self)))
(struct raw-global-ref (name type)
  #:property prop:printable
  (lambda (self) (raw-expr->datum self)))
(struct raw-global-set! (name rhs type)
  #:property prop:printable
  (lambda (self) (raw-expr->datum self)))
(struct raw-return (value)
  #:property prop:printable
  (lambda (self) (raw-expr->datum self)))

;; ---------------------------------------------------------------------------
;; printable datum views

(define (raw-expr-list-datum xs)
  (for/list ([e (in-vector xs)]) (raw-expr->datum e)))

(define (raw-expr->datum e)
  (cond
    [(raw-int? e) (list 'int (raw-int-value e))]
    [(raw-bool? e) (list 'bool (raw-bool-value e))]
    [(raw-char? e) (list 'char (raw-char-code e))]
    [(raw-string? e) (list 'string (raw-string-bytes e))]
    [(raw-bytes? e) (list 'bytes (raw-bytes-bytes e))]
    [(raw-vector? e) (list 'vector (raw-expr-list-datum (raw-vector-exprs e)))]
    [(raw-void? e) (list 'void)]
    [(raw-var? e) (list 'var (raw-var-id e) (raw-var-name e) (rt-type->datum (raw-var-type e)))]
    [(raw-prim? e) (list 'prim (raw-prim-op e) (raw-expr-list-datum (raw-prim-args e)))]
    [(raw-call? e) (list 'call (raw-call-callee e)
                         (raw-expr-list-datum (raw-call-args e))
                         (raw-call-ret e))]
    [(raw-if? e) (list 'if (raw-expr->datum (raw-if-test e))
                       (raw-expr->datum (raw-if-then e))
                       (raw-expr->datum (raw-if-alt e)))]
    [(raw-when? e) (list 'when (raw-expr->datum (raw-when-test e))
                         (raw-expr-list-datum (raw-when-body e)))]
    [(raw-while? e) (list 'while (raw-expr->datum (raw-while-test e))
                          (raw-expr-list-datum (raw-while-body e)))]
    [(raw-begin? e) (list 'begin (raw-expr-list-datum (raw-begin-exprs e)))]
    [(raw-let? e)
     (list 'let
           (for/list ([b (in-vector (raw-let-bindings e))])
             (list (raw-let-binding-id b)
                   (raw-let-binding-name b)
                   (rt-type->datum (raw-let-binding-type b))
                   (raw-expr->datum (raw-let-binding-init b))))
           (raw-expr-list-datum (raw-let-body e)))]
    [(raw-let-binding? e)
     (list 'binding (raw-let-binding-id e) (raw-let-binding-name e)
           (rt-type->datum (raw-let-binding-type e))
           (raw-expr->datum (raw-let-binding-init e)))]
    [(raw-set!? e) (list 'set! (raw-set!-id e) (raw-set!-name e)
                         (raw-expr->datum (raw-set!-rhs e))
                         (rt-type->datum (raw-set!-type e)))]
    [(raw-global-ref? e) (list 'global-ref (raw-global-ref-name e)
                               (rt-type->datum (raw-global-ref-type e)))]
    [(raw-global-set!? e) (list 'global-set! (raw-global-set!-name e)
                                (raw-expr->datum (raw-global-set!-rhs e))
                                (rt-type->datum (raw-global-set!-type e)))]
    [(raw-return? e)
     (list 'return (and (raw-return-value e)
                        (raw-expr->datum (raw-return-value e))))]
    [else (printable->datum e)]))

(define (raw-global->datum g)
  (list 'raw-global
        (list 'name (raw-global-name g))
        (list 'type (rt-type->datum (raw-global-type g)))
        (list 'init (raw-expr->datum (raw-global-init g)))))

(define (raw-module->datum m)
  (list 'raw-module
        (list 'path (raw-module-path m))
        (list 'init-name (raw-module-init-name m))
        (list 'globals
              (for/list ([g (in-vector (raw-module-globals m))])
                (raw-global->datum g)))))

(define (raw-function->datum f)
  (list 'raw-function
        (list 'name (raw-function-name f))
        (list 'params (for/list ([p (in-vector (raw-function-params f))])
                        (list (rt-type->datum (raw-param-type p)) (raw-param-id p)
                              (raw-param-name p))))
        (list 'ret (rt-type->datum (raw-function-ret f)))
        (list 'body (raw-expr-list-datum (raw-function-body f)))))

(define (raw-program->datum p)
  (list 'raw-program
        (list 'entry (raw-program-entry p))
        (list 'functions
              (for/list ([f (in-vector (raw-program-functions p))])
                (raw-function->datum f)))
        (list 'globals
              (for/list ([g (in-vector (raw-program-globals p))])
                (raw-global->datum g)))
        (list 'modules
              (for/list ([m (in-vector (raw-program-modules p))])
                (raw-module->datum m)))))
