#lang racket/base

;; scheme minimal core AST (binding-resolved lexical variables, lifted lambdas).
;;
;; Lexical variable references use unique integer binding ids assigned by the
;; frontend; globals use unique id symbols.  Backend lowering never looks up
;; variables by source symbol.

(provide
 (struct-out sc-program)
 (struct-out sc-module)
 (struct-out sc-global)
 (struct-out sc-define)
 (struct-out sc-function)
 (struct-out sc-const)
 (struct-out sc-string-lit)
 (struct-out sc-bytes-lit)
 (struct-out sc-vector-lit)
 (struct-out sc-var)
 (struct-out sc-global-ref)
 (struct-out sc-global-set!)
 (struct-out sc-if)
 (struct-out sc-begin)
 (struct-out sc-closure)
 (struct-out sc-set!)
 (struct-out sc-prim)
 (struct-out sc-app)
 sc-program->datum sc-expr->datum sc-function->datum)

(require racket/vector
         "../../../compiler/common/api.rkt")

(struct sc-program (entry entry-wrapper functions globals modules)
  #:property prop:printable
  (lambda (self) (sc-program->datum self)))
(struct sc-module (path init-name globals items)
  #:property prop:printable
  (lambda (self) (list 'sc-module (sc-module-path self)
                       (sc-module-init-name self)
                       (for/list ([g (in-vector (sc-module-globals self))])
                         (sc-global-id g)))))
(struct sc-global (id name)
  #:property prop:printable
  (lambda (self) (list 'sc-global (sc-global-id self) (sc-global-name self))))
(struct sc-define (id expr)
  #:property prop:printable
  (lambda (self) (list 'sc-define (sc-define-id self)
                       (sc-expr->datum (sc-define-expr self)))))
(struct sc-function (id name param-ids rest-id free-ids body)
  #:property prop:printable
  (lambda (self) (sc-function->datum self)))

(struct sc-const (value)
  #:property prop:printable
  (lambda (self) (sc-expr->datum self)))
(struct sc-string-lit (value)
  #:property prop:printable
  (lambda (self) (list 'string-lit (sc-string-lit-value self))))
(struct sc-bytes-lit (value)
  #:property prop:printable
  (lambda (self) (list 'bytes-lit (bytes-length (sc-bytes-lit-value self)))))
(struct sc-vector-lit (items)
  #:property prop:printable
  (lambda (self) (list 'vector-lit (expr-list-datum (sc-vector-lit-items self)))))
(struct sc-var (binding-id)
  #:property prop:printable
  (lambda (self) (sc-expr->datum self)))
(struct sc-global-ref (id)
  #:property prop:printable
  (lambda (self) (sc-expr->datum self)))
(struct sc-global-set! (id value)
  #:property prop:printable
  (lambda (self) (sc-expr->datum self)))
(struct sc-if (test then alt)
  #:property prop:printable
  (lambda (self) (sc-expr->datum self)))
(struct sc-begin (exprs)
  #:property prop:printable
  (lambda (self) (sc-expr->datum self)))
(struct sc-closure (fn-id free-ids)
  #:property prop:printable
  (lambda (self) (sc-expr->datum self)))
(struct sc-set! (binding-id value)
  #:property prop:printable
  (lambda (self) (sc-expr->datum self)))
(struct sc-prim (op args)
  #:property prop:printable
  (lambda (self) (sc-expr->datum self)))
(struct sc-app (callee args)
  #:property prop:printable
  (lambda (self) (sc-expr->datum self)))

(define (expr-list-datum xs)
  (for/list ([e (in-vector xs)]) (sc-expr->datum e)))

(define (sc-expr->datum e)
  (cond
    [(sc-const? e) (list 'const (sc-const-value e))]
    [(sc-string-lit? e) (list 'string-lit (sc-string-lit-value e))]
    [(sc-bytes-lit? e) (list 'bytes-lit (bytes-length (sc-bytes-lit-value e)))]
    [(sc-vector-lit? e) (list 'vector-lit (expr-list-datum (sc-vector-lit-items e)))]
    [(sc-var? e) (list 'var (sc-var-binding-id e))]
    [(sc-global-ref? e) (list 'global-ref (sc-global-ref-id e))]
    [(sc-global-set!? e) (list 'global-set! (sc-global-set!-id e)
                               (sc-expr->datum (sc-global-set!-value e)))]
    [(sc-if? e) (list 'if (sc-expr->datum (sc-if-test e))
                      (sc-expr->datum (sc-if-then e))
                      (sc-expr->datum (sc-if-alt e)))]
    [(sc-begin? e) (list 'begin (expr-list-datum (sc-begin-exprs e)))]
    [(sc-closure? e) (list 'closure (sc-closure-fn-id e)
                           (vector->list (sc-closure-free-ids e)))]
    [(sc-set!? e) (list 'set! (sc-set!-binding-id e)
                        (sc-expr->datum (sc-set!-value e)))]
    [(sc-prim? e) (list 'prim (sc-prim-op e) (expr-list-datum (sc-prim-args e)))]
    [(sc-app? e) (list 'app (sc-expr->datum (sc-app-callee e))
                       (expr-list-datum (sc-app-args e)))]
    [else (printable->datum e)]))

(define (sc-function->datum f)
  (list 'sc-function
        (sc-function-id f)
        (vector->list (sc-function-param-ids f))
        (sc-function-rest-id f)
        (vector->list (sc-function-free-ids f))
        (sc-expr->datum (sc-function-body f))))

(define (sc-program->datum p)
  (list 'sc-program
        (sc-program-entry p)
        (sc-program-entry-wrapper p)
        (for/list ([f (in-vector (sc-program-functions p))])
          (sc-function->datum f))
        (for/list ([g (in-vector (sc-program-globals p))])
          (list (sc-global-id g) (sc-global-name g)))
        (for/list ([m (in-vector (sc-program-modules p))])
          (printable->datum m))))
