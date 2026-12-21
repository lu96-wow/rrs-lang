#lang racket/base

;; rt AST: typed struct variants with explicit printable views.

(provide
 (struct-out rt-program)
 (struct-out rt-module)
 (struct-out rt-global)
 (struct-out rt-function)
 (struct-out rt-param)
 (struct-out rt-int)
 (struct-out rt-bool)
 (struct-out rt-void)
 (struct-out rt-var)
 (struct-out rt-prim)
 (struct-out rt-call)
 (struct-out rt-if)
 (struct-out rt-begin)
 (struct-out rt-let)
 (struct-out rt-let-binding)
 (struct-out rt-set!)
 (struct-out rt-return)
 (struct-out rt-global-ref)
 (struct-out rt-global-set!)
 rt-program->datum rt-module->datum rt-global->datum
 rt-function->datum rt-expr->datum)

(require racket/vector
         "../../common/api.rkt")

(struct rt-program (entry functions globals modules)
  #:property prop:printable
  (lambda (self) (rt-program->datum self)))
(struct rt-module (path init-name globals)
  #:property prop:printable
  (lambda (self) (rt-module->datum self)))
(struct rt-global (name type init)
  #:property prop:printable
  (lambda (self) (rt-global->datum self)))
(struct rt-function (name params ret body)
  #:property prop:printable
  (lambda (self) (rt-function->datum self)))
(struct rt-param (type name)
  #:property prop:printable
  (lambda (self) (list 'rt-param (rt-param-type self) (rt-param-name self))))

(struct rt-int (value)
  #:property prop:printable
  (lambda (self) (rt-expr->datum self)))
(struct rt-bool (value)
  #:property prop:printable
  (lambda (self) (rt-expr->datum self)))
(struct rt-void ()
  #:property prop:printable
  (lambda (self) (rt-expr->datum self)))
(struct rt-var (name type)
  #:property prop:printable
  (lambda (self) (rt-expr->datum self)))
(struct rt-prim (op args)
  #:property prop:printable
  (lambda (self) (rt-expr->datum self)))
(struct rt-call (callee args ret)
  #:property prop:printable
  (lambda (self) (rt-expr->datum self)))
(struct rt-if (test then alt)
  #:property prop:printable
  (lambda (self) (rt-expr->datum self)))
(struct rt-begin (exprs)
  #:property prop:printable
  (lambda (self) (rt-expr->datum self)))
(struct rt-let (bindings body)
  #:property prop:printable
  (lambda (self) (rt-expr->datum self)))
(struct rt-let-binding (name type init)
  #:property prop:printable
  (lambda (self) (rt-expr->datum self)))
(struct rt-set! (name rhs type)
  #:property prop:printable
  (lambda (self) (rt-expr->datum self)))
(struct rt-global-ref (name type)
  #:property prop:printable
  (lambda (self) (rt-expr->datum self)))
(struct rt-global-set! (name rhs type)
  #:property prop:printable
  (lambda (self) (rt-expr->datum self)))
(struct rt-return (value)
  #:property prop:printable
  (lambda (self) (rt-expr->datum self)))

;; ---------------------------------------------------------------------------
;; printable datum views

(define (expr-list-datum xs)
  (for/list ([e (in-vector xs)]) (rt-expr->datum e)))

(define (rt-expr->datum e)
  (cond
    [(rt-int? e) (list 'int (rt-int-value e))]
    [(rt-bool? e) (list 'bool (rt-bool-value e))]
    [(rt-void? e) (list 'void)]
    [(rt-var? e) (list 'var (rt-var-name e) (rt-var-type e))]
    [(rt-prim? e) (list 'prim (rt-prim-op e) (expr-list-datum (rt-prim-args e)))]
    [(rt-call? e) (list 'call (rt-call-callee e)
                        (expr-list-datum (rt-call-args e))
                        (rt-call-ret e))]
    [(rt-if? e) (list 'if (rt-expr->datum (rt-if-test e))
                      (rt-expr->datum (rt-if-then e))
                      (rt-expr->datum (rt-if-alt e)))]
    [(rt-begin? e) (list 'begin (expr-list-datum (rt-begin-exprs e)))]
    [(rt-let? e)
     (list 'let
           (for/list ([b (in-vector (rt-let-bindings e))])
             (list (rt-let-binding-name b)
                   (rt-let-binding-type b)
                   (rt-expr->datum (rt-let-binding-init b))))
           (expr-list-datum (rt-let-body e)))]
    [(rt-let-binding? e)
     (list 'binding (rt-let-binding-name e) (rt-let-binding-type e)
           (rt-expr->datum (rt-let-binding-init e)))]
    [(rt-set!? e) (list 'set! (rt-set!-name e)
                        (rt-expr->datum (rt-set!-rhs e))
                        (rt-set!-type e))]
    [(rt-global-ref? e) (list 'global-ref (rt-global-ref-name e)
                              (rt-global-ref-type e))]
    [(rt-global-set!? e) (list 'global-set! (rt-global-set!-name e)
                               (rt-expr->datum (rt-global-set!-rhs e))
                               (rt-global-set!-type e))]
    [(rt-return? e)
     (list 'return (and (rt-return-value e) (rt-expr->datum (rt-return-value e))))]
    [else (printable->datum e)]))

(define (rt-global->datum g)
  (list 'rt-global
        (list 'name (rt-global-name g))
        (list 'type (rt-global-type g))
        (list 'init (rt-expr->datum (rt-global-init g)))))

(define (rt-module->datum m)
  (list 'rt-module
        (list 'path (rt-module-path m))
        (list 'init-name (rt-module-init-name m))
        (list 'globals
              (for/list ([g (in-vector (rt-module-globals m))])
                (rt-global->datum g)))))

(define (rt-function->datum f)
  (list 'rt-function
        (list 'name (rt-function-name f))
        (list 'params (for/list ([p (in-vector (rt-function-params f))])
                        (list (rt-param-type p) (rt-param-name p))))
        (list 'ret (rt-function-ret f))
        (list 'body (expr-list-datum (rt-function-body f)))))

(define (rt-program->datum p)
  (list 'rt-program
        (list 'entry (rt-program-entry p))
        (list 'functions
              (for/list ([f (in-vector (rt-program-functions p))])
                (rt-function->datum f)))
        (list 'globals
              (for/list ([g (in-vector (rt-program-globals p))])
                (rt-global->datum g)))
        (list 'modules
              (for/list ([m (in-vector (rt-program-modules p))])
                (rt-module->datum m)))))
