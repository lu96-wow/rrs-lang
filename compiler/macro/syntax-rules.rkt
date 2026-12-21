#lang racket/base

;; Host-backed `syntax-rules` transformer compiler.
;;
;; Patterns and templates are compiled to depth-checked plans in
;; `syntax-plan.rkt`.  Matching splits at the fixed tail length instead of
;; backtracking, and template expansion preserves each template node's own
;; syntax context (scopes/srcloc/props).

(provide make-syntax-rules-transformer
         match-syntax
         expand-template)

(require racket/list
         "../common/api.rkt"
         "../common/diagnostics.rkt"
         "../common/error.rkt"
         "context.rkt"
         "initial-env.rkt"
         "syntax-pattern.rkt"
         "syntax-plan.rkt")

(struct rule (pattern template pat-plan tmpl-plan) #:transparent)

(define (current-identifier-comparator ctx)
  (lambda (a b)
    (free-identifier=? (ectx-world ctx) a b (ectx-phase ctx) 'all
                       (initial-lookup (ectx-env ctx)))))

;; Match a pattern (including a syntax-case keyword element) against a form.
(define (match-syntax pattern form lits)
  (define ctx (or (current-expansion-context)
                  (error 'syntax-case-match "no active expansion context")))
  (define lit-list (stx->list lits))
  (unless lit-list
    (raise-syntax-error 'syntax-case-match "literal list must be proper" lits))
  (define-values (plan pvars)
    (compile-pattern-plan pattern lit-list '...))
  (define b (match-plan plan form (current-identifier-comparator ctx)))
  (and b
       (for/vector ([pv (in-list pvars)])
         (hash-ref b (pvar-name pv)))))

(define (infer-binding-value v)
  (cond
    [(list? v)
     (define depths (map (lambda (x) (car (infer-binding-value x))) v))
     (define d (if (null? depths) 0 (apply max depths)))
     (cons (add1 d) (map cdr (map infer-binding-value v)))]
    [else (cons 0 v)]))

(define (normalize-runtime-bindings bindings)
  (for/list ([b (in-list bindings)])
    (define sym (car b))
    (define rest (cdr b))
    (cond
      [(and (pair? rest) (exact-nonnegative-integer? (car rest)))
       (cons sym (cons (car rest) (cdr rest)))]
      [else
       (define inferred (infer-binding-value rest))
       (cons sym (cons (car inferred) (cdr inferred)))])))

;; Runtime template expansion entry used by the `syntax-case-template`
;; primitive.  It accepts either (symbol depth . value) bindings (from the
;; syntax-case compiler) or plain (symbol . value) associations.
(define (expand-template tmpl bindings [defctx #f])
  (define norm (normalize-runtime-bindings bindings))
  (expand-template-from-bindings tmpl norm defctx '...))

;; ---------------------------------------------------------------------------
;; rule compilation

(define (make-syntax-rules-transformer rules-stx)
  (define els (stx->list rules-stx))
  (unless (and els (>= (length els) 3))
    (raise-syntax-error 'syntax-rules
                        "expected (syntax-rules (lit ...) (pattern template) ...)"
                        rules-stx))
  (define custom-ellipsis? (identifier? (cadr els)))
  (define ellipsis-sym (if custom-ellipsis? (stx-e (cadr els)) '...))
  (define lits-stx (if custom-ellipsis? (caddr els) (cadr els)))
  (define rule-forms (if custom-ellipsis? (cdddr els) (cddr els)))
  (when (and custom-ellipsis? (null? rule-forms))
    (raise-syntax-error 'syntax-rules "missing syntax-rules clause" rules-stx))
  (define lits (stx->list lits-stx))
  (unless lits
    (raise-syntax-error 'syntax-rules "expected a proper literal list" lits-stx))
  (for ([lit (in-list lits)])
    (unless (identifier? lit)
      (raise-syntax-error 'syntax-rules "literal must be an identifier" lit)))
  (define lit-syms (map stx-e lits))
  (when (memq ellipsis-sym lit-syms)
    (raise-syntax-error 'syntax-rules "ellipsis identifier cannot be a literal"
                        lits-stx))
  (define rules
    (for/list ([r (in-list rule-forms)])
      (define rels (stx->list r))
      (unless (and rels (= (length rels) 2))
        (raise-syntax-error 'syntax-rules "expected (pattern template)" r))
      (define pat (car rels))
      (define tmpl (cadr rels))
      (define pe (stx-e pat))
      (unless (pair? pe)
        (raise-syntax-error 'syntax-rules "pattern must start with a keyword" pat))
      ;; Compile the pattern after the rule keyword (which may be `_`).
      (define pat-tail (syntax-cdr pat))
      (define-values (pat-plan pvars)
        (compile-pattern-plan pat-tail lits ellipsis-sym))
      (define pvar-table
        (for/hash ([pv (in-list pvars)])
          (values (pvar-name pv) pv)))
      (define tmpl-plan
        (compile-template-plan tmpl pvar-table ellipsis-sym))
      (rule pat tmpl pat-plan tmpl-plan)))

  (lambda (stx)
    (define ctx (or (current-expansion-context)
                    (error 'syntax-rules "no active expansion context")))
    (define cmp (current-identifier-comparator ctx))
    (let loop ([rs rules])
      (cond
        [(null? rs)
         (raise-syntax-error 'syntax-rules "no matching syntax-rules pattern" stx)]
        [else
         (define r (car rs))
         (define form-tail (if (syntax-pair? stx) (syntax-cdr stx) stx))
         (define b (match-plan (rule-pat-plan r) form-tail cmp))
         (if b
             (expand-template-plan (rule-tmpl-plan r) b)
             (loop (cdr rs)))]))))
