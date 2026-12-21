#lang racket/base

;; RV64 frame layout planning over the rt struct AST.

(provide fn-layout? fn-layout fn-layout-nparams fn-layout-capacity fn-layout-frame-size
         slot-offset function-layout entry-label align-up)

(require racket/match
         racket/vector
         "../../abi/api.rkt"
         "../../lang/rt/ast.rkt")

(define frame-header-bytes abi-frame-header-bytes)

(define (align-up n align)
  (let* ([a (max 1 align)]
         [r (modulo n a)])
    (if (zero? r) n (+ n (- a r)))))

(define (slot-offset index) (+ frame-header-bytes (* 8 index)))

;; ---------------------------------------------------------------------------
;; layout estimation over struct AST

(define (expr-nodes e)
  (match e
    [(rt-int _) 1]
    [(rt-bool _) 1]
    [(rt-void) 1]
    [(rt-var _ _) 1]
    [(rt-prim _ args)
     (+ 1 (for/sum ([a (in-vector args)]) (expr-nodes a)))]
    [(rt-call _ args _)
     (+ 1 (for/sum ([a (in-vector args)]) (expr-nodes a)))]
    [(rt-if test then alt)
     (+ 1 (expr-nodes test) (expr-nodes then) (expr-nodes alt))]
    [(rt-begin exprs)
     (+ 1 (for/sum ([x (in-vector exprs)]) (expr-nodes x)))]
    [(rt-let bindings body)
     (+ 1
        (for/sum ([b (in-vector bindings)]) (expr-nodes (rt-let-binding-init b)))
        (for/sum ([x (in-vector body)]) (expr-nodes x))
        (vector-length bindings))]
    [(rt-set! _ rhs _) (+ 1 (expr-nodes rhs))]
    [(rt-return #f) 1]
    [(rt-return v) (+ 1 (expr-nodes v))]
    [_ 1]))

(define (let-var-count e)
  (match e
    [(rt-prim _ args) (for/sum ([a (in-vector args)]) (let-var-count a))]
    [(rt-call _ args _) (for/sum ([a (in-vector args)]) (let-var-count a))]
    [(rt-if test then alt)
     (+ (let-var-count test) (let-var-count then) (let-var-count alt))]
    [(rt-begin exprs) (for/sum ([x (in-vector exprs)]) (let-var-count x))]
    [(rt-let bindings body)
     (+ (vector-length bindings)
        (for/sum ([b (in-vector bindings)]) (let-var-count (rt-let-binding-init b)))
        (for/sum ([x (in-vector body)]) (let-var-count x)))]
    [(rt-set! _ rhs _) (let-var-count rhs)]
    [(rt-return v) (if v (let-var-count v) 0)]
    [_ 0]))

(define (body-nodes body)
  (for/sum ([e (in-vector body)]) (expr-nodes e)))
(define (body-let-vars body)
  (for/sum ([e (in-vector body)]) (let-var-count e)))

(struct fn-layout (nparams capacity frame-size) #:transparent)

(define (function-layout f)
  (define params (rt-function-params f))
  (define body (rt-function-body f))
  (define nparams (vector-length params))
  (define capacity (+ nparams (body-let-vars body) (body-nodes body) 8))
  (define frame-size (align-up (+ frame-header-bytes (* 8 capacity)) 16))
  (fn-layout nparams capacity frame-size))

(define (entry-label name)
  (string->symbol (format "rt_fn_~a" name)))


