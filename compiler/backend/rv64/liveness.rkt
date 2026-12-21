#lang racket/base

;; Structured backward liveness analysis for the current rt AST.
;;
;; Binding keys are the binder AST nodes themselves (rt-param for parameters,
;; rt-let-binding for let bindings); the analysis and codegen share the same
;; AST objects, so keys are compared with eq?.
;;
;; The result records live-before/live-after binding-key sets for every
;; expression node.  Codegen uses live-after at non-tail call nodes to emit
;; code-map live-slot entries.  Temporary slots introduced by codegen are not
;; represented here yet; full slot-level liveness belongs to the future
;; rv64-mir path.

(provide liveness?
         analyze-rt-function-liveness
         liveness-live-before
         liveness-live-after
         liveness-entry-live)

(require racket/list
         racket/match
         "../../lang/rt/ast.rkt")

(struct liveness (before-table after-table entry-live-set)
  #:transparent)

(define (liveness-live-before lr node)
  (hash-ref (liveness-before-table lr) node '()))

(define (liveness-live-after lr node)
  (hash-ref (liveness-after-table lr) node '()))

(define (liveness-entry-live lr)
  (liveness-entry-live-set lr))

;; ---------------------------------------------------------------------------
;; small eq?-set helpers

(define (live-add s k)
  (if (memq k s) s (cons k s)))

(define (live-member? s k) (and (memq k s) #t))

(define (live-remove s k)
  (cond
    [(null? s) '()]
    [(eq? (car s) k) (cdr s)]
    [else (cons (car s) (live-remove (cdr s) k))]))

(define (live-union a b)
  (for/fold ([out a]) ([k (in-list b)])
    (live-add out k)))

(define (env-lookup env name form)
  (define k (hash-ref env name #f))
  (unless k
    (error 'rt-liveness "unbound rt variable ~a in ~s" name form))
  k)

(define (analyze-rt-function-liveness f)
  (define before (make-hasheq))
  (define after (make-hasheq))
  (define (record! node in out)
    (hash-set! before node in)
    (hash-set! after node out)
    in)

  (define (expr-seq exprs env out)
    (define xs* (if (vector? exprs) (vector->list exprs) exprs))
    (let loop ([xs (reverse xs*)] [live out])
      (cond
        [(null? xs) live]
        [else (loop (cdr xs) (expr (car xs) env live))])))

  (define (expr-list args env out)
    (define xs* (if (vector? args) (vector->list args) args))
    (let loop ([xs (reverse xs*)] [live out])
      (cond
        [(null? xs) live]
        [else (loop (cdr xs) (expr (car xs) env live))])))

  (define (expr e env out)
    (define in
      (match e
        [(rt-int _) out]
        [(rt-bool _) out]
        [(rt-void) out]
        [(rt-var name _) (live-add out (env-lookup env name e))]
        [(rt-prim _ args) (expr-list args env out)]
        [(rt-call _ args _) (expr-list args env out)]
        [(rt-if test then alt)
         (define in-then (expr then env out))
         (define in-alt (expr alt env out))
         (expr test env (live-union in-then in-alt))]
        [(rt-begin exprs) (expr-seq exprs env out)]
        [(rt-let bindings body)
         ;; rt `let` binds sequentially in both parser and codegen: each init is
         ;; evaluated before its own binding is visible.
         (define env-before
           (for/list ([b (in-vector bindings)])
             (begin0 env
               (set! env (hash-set env (rt-let-binding-name b) b)))))
         (define body-in (expr-seq body env out))
         (for/fold ([live body-in]) ([b (in-list (reverse (vector->list bindings)))]
                                     [env-i (in-list (reverse env-before))])
           (expr (rt-let-binding-init b) env-i (live-remove live b)))]
        [(rt-set! name rhs _)
         (define key (env-lookup env name e))
         (expr rhs env (live-remove out key))]
        [(rt-return #f) '()]
        [(rt-return v) (expr v env '())]
        [_ out]))
    (record! e in out))

  ;; Parameters bind at function entry; body is a sequential expression list.
  (define env (make-immutable-hasheq))
  (define params (rt-function-params f))
  (set! env (for/fold ([e env]) ([p (in-vector params)])
              (hash-set e (rt-param-name p) p)))
  (define entry-live
    (expr-seq (vector->list (rt-function-body f)) env '()))
  (liveness before after entry-live))
