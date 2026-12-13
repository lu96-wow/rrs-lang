#lang racket/base

;; Phase-1 evaluator.  It interprets fully expanded phase-1 syntax directly.

(provide eval-for-syntax
         eval-expression)

(require racket/list
         "../common/api.rkt"
         "context.rkt"
         "../common/error.rkt"
         "initial-env.rkt"
         "phase1-env.rkt"
         "syntax-rules.rkt")

(define uninitialized (gensym 'uninitialized))

(define (eval-for-syntax stx ctx frame prims)
  (eval-expression stx ctx frame prims))

(define (eval-expression s ctx frame prims)
  (define e (stx-e s))
  (cond
    [(and (symbol? e) (eq? e 'nil)) 'nil]
    [(symbol? e) (eval-identifier s ctx frame prims)]
    [(and (pair? e) (identifier? (car e)))
     (define tag (resolve-core-tag (car e) ctx))
     (case tag
       [(#%app) (eval-application s ctx frame prims)]
       [(#%datum) (stx->datum (cdr e))]
       [(#%top) (error 'phase1 "unbound identifier: ~a" (stx->datum (cdr e)))]
       [(quote)
        (define els (stx->list s))
        (unless (and els (= (length els) 2))
          (raise-syntax-error 'quote "malformed quote" s))
        (stx->datum (cadr els))]
       [(quote-syntax)
        (define els (stx->list s))
        (unless (and els (= (length els) 2))
          (raise-syntax-error 'quote-syntax "malformed quote-syntax" s))
        (cadr els)]
       [(if) (eval-if s ctx frame prims)]
       [(begin) (eval-begin s ctx frame prims)]
       [(lambda) (eval-lambda s ctx frame prims)]
       [(set!) (eval-assignment s ctx frame prims)]
       [(#%define-values) (eval-define-values s ctx frame prims)]
       [(#%letrec-values) (eval-letrec-values s ctx frame prims)]
       [(syntax-rules) (make-syntax-rules-transformer s)]
       [else (error 'phase1 "cannot evaluate core form at phase 1: ~a" tag)])]
    [else (error 'phase1 "cannot evaluate datum at phase 1: ~a" (stx->datum s))]))

(define (resolve-core-tag id ctx)
  (define b (resolve id (ectx-phase ctx) 'value
                     (initial-lookup (ectx-env ctx))))
  (cond
    [(eq? b 'ambiguous) (error 'phase1 "ambiguous identifier: ~a" (stx->datum id))]
    [(and (binding? b) (eq? (binding-kind b) 'core-form)) (binding-payload b)]
    [else #f]))

(define (eval-identifier s ctx frame prims)
  (define b (resolve s (ectx-phase ctx) 'value
                     (initial-lookup (ectx-env ctx))))
  (cond
    [(eq? b 'ambiguous) (error 'phase1 "ambiguous identifier: ~a" (stx->datum s))]
    [(not b) (error 'phase1 "unbound identifier: ~a" (stx->datum s))]
    [(eq? (binding-kind b) 'variable)
     (define key (binding-payload b))
     (define cell (eval-frame-lookup-box frame key))
     (unless cell
       (error 'phase1 "uninitialized phase-1 variable: ~a" (stx->datum s)))
     (define v (unbox cell))
     (when (eq? v uninitialized)
       (error 'phase1 "phase-1 variable used before initialization: ~a"
              (stx->datum s)))
     v]
    [(eq? (binding-kind b) 'primitive)
     (define id (binding-payload b))
     (or (hash-ref prims id #f)
         (error 'phase1 "primitive not available at phase 1: ~a" id))]
    [(eq? (binding-kind b) 'transformer)
     (define payload (binding-payload b))
     (if (and (pair? payload) (procedure? (cdr payload)))
         (cdr payload)
         payload)]
    [else (error 'phase1 "core form used as a value: ~a" (stx->datum s))]))

(define (eval-application s ctx frame prims)
  (define els (stx->list s))
  (unless (and els (pair? els))
    (raise-syntax-error '#%app "malformed application" s))
  (define rator (eval-expression (cadr els) ctx frame prims))
  (define args (for/list ([a (in-list (cddr els))])
                 (eval-expression a ctx frame prims)))
  (unless (procedure? rator)
    (error 'phase1 "application of a non-procedure: ~a" (stx->datum (cadr els))))
  (apply rator args))

(define (eval-if s ctx frame prims)
  (define els (stx->list s))
  (unless (and els (= (length els) 4))
    (raise-syntax-error 'if "expected (if test then else)" s))
  (if (eval-expression (cadr els) ctx frame prims)
      (eval-expression (caddr els) ctx frame prims)
      (eval-expression (cadddr els) ctx frame prims)))

(define (eval-begin s ctx frame prims)
  (define els (stx->list s))
  (unless els (raise-syntax-error 'begin "malformed begin" s))
  (define out (void))
  (for ([e (in-list (cdr els))])
    (set! out (eval-expression e ctx frame prims)))
  out)

(define (eval-lambda s ctx frame prims)
  (define els (stx->list s))
  (unless (and els (>= (length els) 3))
    (raise-syntax-error 'lambda "expected (lambda (id ...) body ...)" s))
  (define formals (stx->list (cadr els)))
  (unless (and formals (andmap identifier? formals))
    (raise-syntax-error 'lambda "lambda formals must be identifiers" s))
  (define names (map stx-e formals))
  (unless (= (length names) (length (remove-duplicates names)))
    (raise-syntax-error 'lambda "duplicate lambda formal" s))
  (define body (cddr els))
  (lambda args
    (unless (= (length args) (length names))
      (error 'phase1 "wrong number of arguments: expected ~a, got ~a"
             (length names) (length args)))
    (define f (make-eval-frame frame))
    (for ([id (in-list formals)] [v (in-list args)])
      (define b (resolve id (ectx-phase ctx) 'value
                         (initial-lookup (ectx-env ctx))))
      (unless (and (binding? b) (eq? (binding-kind b) 'variable))
        (error 'phase1 "lambda formal has no variable binding: ~a" (stx->datum id)))
      (eval-frame-define! f (binding-payload b) v))
    (eval-body body f ctx prims)))

(define (eval-body forms frame ctx prims)
  (define out (void))
  (for ([s (in-list forms)])
    (set! out (eval-expression s ctx frame prims)))
  out)

(define (eval-assignment s ctx frame prims)
  (define els (stx->list s))
  (unless (and els (= (length els) 3))
    (raise-syntax-error 'set! "expected (set! id rhs)" s))
  (define id (cadr els))
  (define b (resolve id (ectx-phase ctx) 'value
                     (initial-lookup (ectx-env ctx))))
  (cond
    [(eq? b 'ambiguous) (error 'phase1 "ambiguous set! target: ~a" (stx->datum id))]
    [(not b) (error 'phase1 "set! target is unbound: ~a" (stx->datum id))]
    [(not (eq? (binding-kind b) 'variable))
     (error 'phase1 "set! target is not a variable: ~a" (stx->datum id))]
    [else
     (define v (eval-expression (caddr els) ctx frame prims))
     (define key (binding-payload b))
     (define cell (eval-frame-lookup-box frame key))
     (unless cell (error 'phase1 "uninitialized phase-1 variable: ~a" (stx->datum id)))
     (set-box! cell v)
     (void)]))

(define (eval-letrec-values s ctx frame prims)
  (define els (stx->list s))
  (unless (and els (>= (length els) 2))
    (raise-syntax-error '#%letrec-values "malformed #%letrec-values" s))
  (define clause-list (stx->list (cadr els)))
  (unless clause-list
    (raise-syntax-error '#%letrec-values "malformed clause list" s))
  (define clauses
    (for/list ([cl (in-list clause-list)])
      (define ce (stx->list cl))
      (unless (and ce (= (length ce) 2))
        (raise-syntax-error '#%letrec-values "expected ((id) rhs)" cl))
      (define ids (stx->list (car ce)))
      (unless (and ids (= (length ids) 1) (identifier? (car ids)))
        (raise-syntax-error '#%letrec-values "expected one identifier" cl))
      (list (car ids) (cadr ce))))
  (define f (make-eval-frame frame))
  (define keys
    (for/list ([cl (in-list clauses)])
      (define id (car cl))
      (define b (resolve id (ectx-phase ctx) 'value
                         (initial-lookup (ectx-env ctx))))
      (unless (and (binding? b) (eq? (binding-kind b) 'variable))
        (error 'phase1 "letrec identifier has no variable binding: ~a"
               (stx->datum id)))
      (define key (binding-payload b))
      (eval-frame-define! f key uninitialized)
      key))
  (for ([cl (in-list clauses)] [key (in-list keys)])
    (define rhs (cadr cl))
    (define v (eval-expression rhs ctx f prims))
    (set-box! (eval-frame-lookup-box f key) v))
  (eval-body (cddr els) f ctx prims))

(define (eval-define-values s ctx frame prims)
  (define els (stx->list s))
  (unless (and els (= (length els) 3))
    (raise-syntax-error '#%define-values "expected (#%define-values (id) rhs)" s))
  (define ids (stx->list (cadr els)))
  (unless (and ids (= (length ids) 1) (identifier? (car ids)))
    (raise-syntax-error '#%define-values "only a single identifier is supported" s))
  (define id (car ids))
  (define b (resolve id (ectx-phase ctx) 'value
                     (initial-lookup (ectx-env ctx))))
  (unless (and (binding? b) (eq? (binding-kind b) 'variable))
    (error 'phase1 "definition has no variable binding: ~a" (stx->datum id)))
  (define v (eval-expression (caddr els) ctx frame prims))
  (eval-frame-define! frame (binding-payload b) v)
  (void))
