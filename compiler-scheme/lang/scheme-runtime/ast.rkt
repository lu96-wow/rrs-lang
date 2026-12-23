#lang racket/base

;; scheme-runtime low-level AST (design/scheme-runtime.md).
;;
;; All values are raw 64-bit words.  This IR is parsed directly from
;; scheme-runtime modules; it never enters the user scheme macro/Core IR path.

(provide
 (struct-out sr-program)
 (struct-out sr-module)
 (struct-out sr-function)
 (struct-out sr-const)
 (struct-out sr-var)
 (struct-out sr-let)
 (struct-out sr-set!)
 (struct-out sr-begin)
 (struct-out sr-if)
 (struct-out sr-while)
 (struct-out sr-return)
 (struct-out sr-call)
 (struct-out sr-prim)
 (struct-out sr-label)
 (struct-out sr-reg)
 (struct-out sr-set-reg!)
 (struct-out sr-load64)
 (struct-out sr-store64!)
 (struct-out sr-trap)

 sr-program->datum sr-module->datum sr-function->datum sr-expr->datum)

(require racket/vector
         "../../../compiler/common/api.rkt")

(struct sr-program (modules functions raw-globals exports)
  #:property prop:printable
  (lambda (self) (sr-program->datum self)))

(struct sr-module (path requires provides raw-globals functions)
  #:property prop:printable
  (lambda (self) (sr-module->datum self)))

(struct sr-function (id params body)
  #:property prop:printable
  (lambda (self) (sr-function->datum self)))

;; raw u64 constant (already normalized modulo 2^64)
(struct sr-const (value))
(struct sr-var (name))
;; bindings: vector of (cons name expr), sequential let
(struct sr-let (bindings body))
(struct sr-set! (name expr))
(struct sr-begin (exprs))
(struct sr-if (test then alt))
(struct sr-while (test body))
(struct sr-return (value))
(struct sr-call (callee args))
;; op is a normalized raw operation symbol; args vector
(struct sr-prim (op args))
;; label datum: symbol or label-chain list
(struct sr-label (label))
;; fixed register role symbol: ctx/seg/slim/lim/ap/sfp/rv
(struct sr-reg (role))
(struct sr-set-reg! (role value))
;; offset is an exact byte offset (multiple of 8)
(struct sr-load64 (addr offset))
(struct sr-store64! (addr offset value))
;; external fatal label
(struct sr-trap (label))

(define (expr-list-datum xs)
  (for/list ([e (in-vector xs)]) (sr-expr->datum e)))

(define (sr-expr->datum e)
  (cond
    [(sr-const? e) (list 'raw-const (sr-const-value e))]
    [(sr-var? e) (list 'var (sr-var-name e))]
    [(sr-let? e)
     (list 'let
           (for/list ([b (in-vector (sr-let-bindings e))])
             (list (car b) (sr-expr->datum (cdr b))))
           (sr-expr->datum (sr-let-body e)))]
    [(sr-set!? e) (list 'set! (sr-set!-name e) (sr-expr->datum (sr-set!-expr e)))]
    [(sr-begin? e) (list 'begin (expr-list-datum (sr-begin-exprs e)))]
    [(sr-if? e) (list 'if (sr-expr->datum (sr-if-test e))
                      (sr-expr->datum (sr-if-then e))
                      (sr-expr->datum (sr-if-alt e)))]
    [(sr-while? e) (list 'while (sr-expr->datum (sr-while-test e))
                         (sr-expr->datum (sr-while-body e)))]
    [(sr-return? e) (list 'return (sr-expr->datum (sr-return-value e)))]
    [(sr-call? e) (list 'call (sr-call-callee e)
                        (expr-list-datum (sr-call-args e)))]
    [(sr-prim? e) (list 'raw (sr-prim-op e) (expr-list-datum (sr-prim-args e)))]
    [(sr-label? e) (list 'raw-label (sr-label-label e))]
    [(sr-reg? e) (list 'raw-reg (sr-reg-role e))]
    [(sr-set-reg!? e) (list 'raw-set-reg! (sr-set-reg!-role e)
                            (sr-expr->datum (sr-set-reg!-value e)))]
    [(sr-load64? e) (list 'raw-load64 (sr-expr->datum (sr-load64-addr e))
                          (sr-load64-offset e))]
    [(sr-store64!? e) (list 'raw-store64! (sr-expr->datum (sr-store64!-addr e))
                            (sr-store64!-offset e)
                            (sr-expr->datum (sr-store64!-value e)))]
    [(sr-trap? e) (list 'raw-trap (sr-trap-label e))]
    [else (printable->datum e)]))

(define (sr-function->datum f)
  (list 'sr-function
        (sr-function-id f)
        (vector->list (sr-function-params f))
        (sr-expr->datum (sr-function-body f))))

(define (sr-module->datum m)
  (list 'sr-module
        (module-path->datum (sr-module-path m))
        (for/list ([p (in-vector (sr-module-requires m))])
          (module-path->datum p))
        (vector->list (sr-module-provides m))
        (vector->list (sr-module-raw-globals m))
        (for/list ([f (in-vector (sr-module-functions m))])
          (sr-function->datum f))))

(define (sr-program->datum p)
  (list 'sr-program
        (for/list ([m (in-vector (sr-program-modules p))])
          (sr-module->datum m))
        (for/list ([f (in-vector (sr-program-functions p))])
          (sr-function->datum f))
        (vector->list (sr-program-raw-globals p))
        (vector->list (sr-program-exports p))))
