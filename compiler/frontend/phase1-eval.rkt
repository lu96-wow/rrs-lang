#lang racket/base
(require "../types/api.rkt")

;; Phase-1 evaluator.  It interprets fully expanded syntax directly; this is
;; sufficient for `#%define-syntaxes` and `begin-for-syntax`, and avoids
;; inventing a second IR before parse/core-expr exists.
;;
;; Trunk: eval-for-syntax -> eval-expression.
;; Helpers: identifier/application/if/begin/lambda/assignment evaluation.
;; Local: frame extension and Racket-procedure calls.

(provide eval-for-syntax
         eval-expression)

(require "../common/api.rkt"
         "../common/api.rkt"
         "initial-env.rkt"
         "phase1-env.rkt"
         "expand.rkt")

(define (eval-for-syntax stx ctx frame prims)
  (eval-expression stx ctx frame prims))

(define (eval-expression s ctx frame prims)
  (define e (stx-e s))
  (cond
    [(symbol? e) (eval-identifier s ctx frame prims)]
    [(and (pair? e) (identifier? (car e)))
     (define tag (resolve-core-tag (car e) ctx))
     (case tag
       [(#%app) (eval-application s ctx frame prims)]
       [(#%datum)
        (stx->datum (cdr e))]
       [(#%top)
        (error 'phase1 "unbound identifier: ~a" (stx->datum (cdr e)))]
       [(quote)
        (define els (stx->list s))
        (unless (and els (= (length els) 2))
          (error 'phase1 "malformed quote"))
        (stx->datum (cadr els))]
       [(quote-syntax)
        (define els (stx->list s))
        (unless (and els (= (length els) 2))
          (error 'phase1 "malformed quote-syntax"))
        (cadr els)]
       [(if) (eval-if s ctx frame prims)]
       [(begin) (eval-begin s ctx frame prims)]
       [(lambda) (eval-lambda s ctx frame prims)]
       [(set!) (eval-assignment s ctx frame prims)]
       [else (error 'phase1 "cannot evaluate core form at phase 1: ~a" tag)])]
    [else (error 'phase1 "cannot evaluate datum at phase 1: ~a" (stx->datum s))]))

(define (resolve-core-tag id ctx)
  (define b (resolve-binding id ctx))
  (and (binding? b) (eq? (binding-kind b) 'core-form) (binding-payload b)))

(define (eval-identifier s ctx frame prims)
  (define b (resolve-binding s ctx))
  (cond
    [(eq? b 'ambiguous) (error 'phase1 "ambiguous identifier: ~a" (stx->datum s))]
    [(not b) (error 'phase1 "unbound identifier: ~a" (stx->datum s))]
    [(eq? (binding-kind b) 'variable)
     (define key (binding-payload b))
     (define cell (eval-frame-lookup-box frame key))
     (unless cell (error 'phase1 "uninitialized phase-1 variable: ~a" (stx->datum s)))
     (unbox cell)]
    [(eq? (binding-kind b) 'primitive)
     (define id (binding-payload b))
     (or (hash-ref prims id #f)
         (error 'phase1 "primitive not available at phase 1: ~a" id))]
    [(eq? (binding-kind b) 'transformer)
     (binding-payload b)]
    [else (error 'phase1 "core form used as a value: ~a" (stx->datum s))]))

(define (eval-application s ctx frame prims)
  (define els (stx->list s))
  (unless (and els (pair? els))
    (error 'phase1 "malformed application"))
  (define rator (eval-expression (cadr els) ctx frame prims))
  (define args (for/list ([a (in-list (cddr els))])
                 (eval-expression a ctx frame prims)))
  (apply-procedure rator args))

(define (apply-procedure p args)
  (if (procedure? p)
      (apply p args)
      (error 'phase1 "attempt to call a non-procedure: ~a" p)))

(define (eval-sequence body ctx frame prims)
  (define result (void))
  (for ([e (in-list body)])
    (set! result (eval-expression e ctx frame prims)))
  result)

(define (eval-if s ctx frame prims)
  (define els (stx->list s))
  (unless (and els (or (= (length els) 3) (= (length els) 4)))
    (error 'phase1 "malformed if"))
  (define test (eval-expression (cadr els) ctx frame prims))
  (cond
    [test (eval-expression (caddr els) ctx frame prims)]
    [(= (length els) 4) (eval-expression (cadddr els) ctx frame prims)]
    [else #f]))

(define (eval-begin s ctx frame prims)
  (define els (stx->list s))
  (unless els (error 'phase1 "malformed begin"))
  (eval-sequence (cdr els) ctx frame prims))

(define (eval-assignment s ctx frame prims)
  (define els (stx->list s))
  (unless (and els (= (length els) 3))
    (error 'phase1 "malformed set!"))
  (define id (cadr els))
  (define b (resolve-binding id ctx))
  (unless (and (binding? b) (eq? (binding-kind b) 'variable))
    (error 'phase1 "set! target is not a phase-1 variable: ~a" (stx->datum id)))
  (define cell (eval-frame-lookup-box frame (binding-payload b)))
  (unless cell (error 'phase1 "set! of uninitialized phase-1 variable"))
  (set-box! cell (eval-expression (caddr els) ctx frame prims))
  (void))

(define (eval-lambda s ctx frame prims)
  (define els (stx->list s))
  (unless (and els (>= (length els) 3))
    (error 'phase1 "malformed lambda"))
  (define ids (stx->list (cadr els)))
  (unless (and ids (andmap identifier? ids))
    (error 'phase1 "lambda formals must be identifiers"))
  (define keys
    (for/list ([id (in-list ids)])
      (define b (resolve-binding id ctx))
      (unless (and (binding? b) (eq? (binding-kind b) 'variable))
        (error 'phase1 "lambda formal is not bound: ~a" (stx->datum id)))
      (binding-payload b)))
  (lambda args
    (unless (= (length keys) (length args))
      (error 'phase1 "wrong number of arguments: expected ~a, got ~a"
             (length keys) (length args)))
    (define frame* (make-eval-frame frame))
    (for ([key (in-list keys)]
          [v (in-list args)])
      (eval-frame-define! frame* key v))
    (eval-sequence (cddr els) ctx frame* prims)))
