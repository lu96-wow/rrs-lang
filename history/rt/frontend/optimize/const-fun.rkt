#lang racket/base

;; Constant-function discovery and call folding.
;;
;; A constant function is a function whose body unconditionally returns a
;; scalar literal and whose parameters are unused.  Calls to such functions can
;; be replaced by the returned literal.  Calls with arguments are only folded
;; when every argument is safe to discard, so argument side effects are never
;; removed.

(provide constant-datum?
         constant-fun?
         constant-fun-datum
         constant-fun-arity
         collect-constant-funs
         merge-constant-funs!
         fold-constant-call)

(require racket/list
         "../../compiler/common/api.rkt"
         "../datum.rkt")

(define (constant-datum? v)
  (or (boolean? v)
      (exact-integer? v)
      (and (pair? v) (eq? (car v) 'char))))

(define (constant-fun? x) (and (pair? x) (eq? (car x) 'const-fun)))
(define (make-constant-fun datum arity)
  (list 'const-fun datum arity))
(define (constant-fun-datum f) (list-ref f 1))
(define (constant-fun-arity f) (list-ref f 2))

;; Return (values found? datum).
(define (literal-expr-datum e)
  (if (and (ast? e)
           (eq? (ast-tag e) 'literal)
           (constant-datum? (ast-ref e 0)))
      (values #t (ast-ref e 0))
      (values #f #f)))

(define (constant-value-datum e)
  (cond
    [(not (ast? e)) (values #f #f)]
    [(eq? (ast-tag e) 'literal) (literal-expr-datum e)]
    [(eq? (ast-tag e) 'if)
     ;; A literal test selects exactly one arm; the other arm is not evaluated.
     (define test (ast-ref e 0))
     (define-values (found? b) (literal-expr-datum test))
     (if (and found? (boolean? b))
         (constant-value-datum (ast-ref e (if b 1 2)))
         (values #f #f))]
    [else (values #f #f)]))

;; A block is a constant return when it has exactly one expression and that
;; expression is a constant return.  This covers the parser's block wrapper
;; around a function body without accepting side-effecting prefixes.
(define (constant-body-datum body)
  (cond
    [(not (ast? body)) (values #f #f)]
    [(eq? (ast-tag body) 'return)
     (define v (ast-ref body 0))
     (if v (constant-value-datum v) (values #f #f))]
    [(eq? (ast-tag body) 'block)
     (define es (ast-ref body 0))
     (if (= 1 (length es))
         (constant-body-datum (car es))
         (values #f #f))]
    [else (values #f #f)]))

(define (constant-fun-of tf)
  (define-values (found? datum) (constant-body-datum (typed-fun-body tf)))
  (and found?
       (make-constant-fun datum (length (typed-fun-formals tf)))))

(define (collect-constant-funs m)
  (define table (make-hash))
  (for ([tf (in-list (rt-module-funs m))])
    (define cf (constant-fun-of tf))
    (when cf
      (hash-set! table (typed-fun-label tf) cf)))
  table)

(define (merge-constant-funs! dst src)
  (when src
    (for ([(label cf) (in-hash src)])
      (unless (hash-has-key? dst label)
        (hash-set! dst label cf))))
  dst)

;; Arguments to a folded call are evaluated then discarded.  Literals, variable
;; reads, and pure primitive expressions have no observable effects; calls,
;; memory operations, places, control forms, and inline asm do.
(define (discardable-expr? e)
  (and (ast? e)
       (case (ast-tag e)
         [(literal var lambda-ptr) #t]
         [(prim)
          (define prim (ast-ref e 0))
          (and (not (memq prim '(load store)))
               (for/and ([r (in-list (ast-ref e 1))])
                 (or (not (ast? r)) (discardable-expr? r))))]
         [else #f])))

(define (fold-constant-call e rands const-funs)
  (define label (ast-ref e 0))
  (define table (or const-funs (hash)))
  (define cf (and (hash-has-key? table label)
                  (hash-ref table label)))
  (and cf
       (= (length rands) (constant-fun-arity cf))
       (andmap discardable-expr? rands)
       (ast-literal (ast-src e) (ast-type e) (constant-fun-datum cf))))
