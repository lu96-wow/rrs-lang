#lang racket/base

;; Host-backed `syntax-case`, `with-syntax`, and `syntax`.
;;
;; Pattern/template compilation is shared with syntax-rules via
;; `syntax-plan.rkt`.  Runtime pattern-variable values are threaded through the
;; internal lexical `#%syntax-bindings` form; each binding also carries its
;; compile-time ellipsis depth so `syntax` templates expand with the same plan
;; engine as syntax-rules.

(provide transformer-syntax-case
         transformer-with-syntax
         transformer-syntax)

(require racket/list
         "../common/api.rkt"
         "context.rkt"
         "../common/error.rkt"
         "syntax-pattern.rkt"
         "syntax-plan.rkt")

(struct clause (pattern pvars fender body) #:transparent)
;; pvars is a list of pvar structs from syntax-plan.

;; ---------------------------------------------------------------------------
;; form construction

(define (as-syntax d)
  (if (stx? d) d (datum->syntax d)))

(define (quote-form d loc)
  (introduced-form 'quote (list (as-syntax d)) loc))

(define (quote-syntax-form s loc)
  (introduced-form 'quote-syntax (list (as-syntax s)) loc))

(define (begin-form body loc)
  (cond
    [(null? body) (introduced-form 'begin '() loc)]
    [(null? (cdr body)) (car body)]
    [else (introduced-form 'begin body loc)]))

(define (current-syntax-pvars)
  (define ctx (current-expansion-context))
  (if ctx (ectx-syntax-pvars ctx) '()))

(define (metadata-form pvars loc)
  (define (entry pv)
    (make-syntax-list
     (list (pvar-id pv)
           (stx (pvar-depth pv) empty-scope-set loc (hash)))
     empty-scope-set loc))
  (make-syntax-list (for/list ([pv (in-list pvars)]) (entry pv))
                    empty-scope-set loc))

(define (runtime-bindings-expr pvars loc)
  (cond
    [(null? pvars) (quote-form '() loc)]
    [else
     (introduced-form
      'list
      (for/list ([pv (in-list pvars)])
        (introduced-form
         'cons
         (list (quote-form (pvar-name pv) loc)
               (introduced-form
                'cons
                (list (datum->syntax (pvar-depth pv))
                      (pvar-id pv))
                loc))
         loc))
      loc)]))

(define (let-form bindings body loc)
  (introduced-form 'let (cons (datum->syntax bindings) body) loc))

;; ---------------------------------------------------------------------------
;; clause compilation

(define (parse-clause cl lit-list loc)
  (define els (stx->list cl))
  (unless (and els (>= (length els) 2))
    (raise-syntax-error 'syntax-case "expected (pattern body ...)" cl))
  (define pat (car els))
  (define rest (cdr els))
  (define fender (and (>= (length rest) 2) (car rest)))
  (define body (if fender (cdr rest) rest))
  (define-values (_plan pvars)
    (compile-pattern-plan pat lit-list '...))
  (clause pat pvars fender body))

(define (compile-clauses clauses tmp lits-ids loc outer-pvars)
  (cond
    [(null? clauses)
     (introduced-form 'raise-syntax-error
           (list (quote-form 'syntax-case loc)
                 (datum->syntax "no matching syntax-case pattern")
                 tmp)
           loc)]
    [else
     (define cl (car clauses))
     (define b (fresh-syntax-symbol 'sc-b))
     (define match-call
       (introduced-form 'syntax-case-match
             (list (quote-syntax-form (clause-pattern cl) loc)
                   tmp
                   (quote-syntax-form lits-ids loc))
             loc))
     (define body (clause-body cl))
     (define fender (clause-fender cl))
     (define pvars (clause-pvars cl))
     (define own-names (for/list ([pv (in-list pvars)]) (pvar-name pv)))
     (define inherited
       (for/list ([pv (in-list outer-pvars)]
                  #:unless (memq (pvar-name pv) own-names))
         pv))
     (define all-pvars (append pvars inherited))
     (define next (compile-clauses (cdr clauses) tmp lits-ids loc outer-pvars))
     (define body-expr (begin-form body loc))
     (define checked-expr
       (if fender
           (introduced-form 'if (list fender body-expr next) loc)
           body-expr))
     (define body-form
       (introduced-form '#%syntax-bindings
             (list (metadata-form all-pvars loc) checked-expr)
             loc))
     (define then
       (if (null? pvars)
           body-form
           (let*
             ([pv-bindings
               (for/list ([pv (in-list pvars)] [i (in-naturals)])
                 (list (pvar-id pv)
                       (introduced-form 'syntax-case-ref
                             (list b (quote-form i loc))
                             loc)))])
             (let-form pv-bindings (list body-form) loc))))
     (let-form
      (list (list b match-call))
      (list (introduced-form 'if (list b then next) loc))
      loc)]))

;; ---------------------------------------------------------------------------
;; public transformers

(define (transformer-syntax-case stx)
  (define els (stx->list stx))
  (unless (and els (>= (length els) 4))
    (raise-syntax-error 'syntax-case
                        "expected (syntax-case expr (lit ...) (pattern body ...) ...)"
                        stx))
  (define stx-expr (cadr els))
  (define lits (caddr els))
  (define lit-list (stx->list lits))
  (unless lit-list
    (raise-syntax-error 'syntax-case "literal list must be a proper list" lits))
  (for ([lit (in-list lit-list)])
    (unless (identifier? lit)
      (raise-syntax-error 'syntax-case "literal must be an identifier" lit)))
  (define loc (stx-srcloc stx))
  (define clauses
    (for/list ([cl (in-list (cdddr els))])
      (parse-clause cl lit-list loc)))
  (define tmp (fresh-syntax-symbol 'sc-stx))
  (define outer-pvars (current-syntax-pvars))
  (let-form
   (list (list tmp stx-expr))
   (list (compile-clauses clauses tmp lits loc outer-pvars))
   loc))

(define (transformer-syntax stx)
  (define els (stx->list stx))
  (unless (and els (= (length els) 2))
    (raise-syntax-error 'syntax "expected (syntax template)" stx))
  (define loc (stx-srcloc stx))
  (define pvars (current-syntax-pvars))
  (introduced-form 'syntax-case-template
        (list (quote-syntax-form (cadr els) loc)
              (runtime-bindings-expr pvars loc)
              (quote-syntax-form stx loc))
        loc))

(define (transformer-with-syntax stx)
  (define els (stx->list stx))
  (unless (and els (>= (length els) 3))
    (raise-syntax-error 'with-syntax
                        "expected (with-syntax ((pattern expr) ...) body ...)"
                        stx))
  (define bindings (stx->list (cadr els)))
  (unless bindings
    (raise-syntax-error 'with-syntax "binding list must be a proper list" (cadr els)))
  (define pats '())
  (define exprs '())
  (for ([b (in-list bindings)])
    (define bels (stx->list b))
    (unless (and bels (= (length bels) 2))
      (raise-syntax-error 'with-syntax "expected (pattern expr)" b))
    (set! pats (cons (car bels) pats))
    (set! exprs (cons (cadr bels) exprs)))
  (define pats* (reverse pats))
  (define exprs* (reverse exprs))
  (define loc (stx-srcloc stx))
  (define list-expr
    (introduced-form 'datum->syntax
          (list (quote-syntax-form stx loc)
                (datum->syntax (cons 'list exprs*)))
          loc))
  (define pat-list (datum->syntax/context stx pats*))
  (define clause (datum->syntax/context stx (cons pat-list (cddr els))))
  (introduced-form 'syntax-case
        (list list-expr
              (datum->syntax '())
              clause)
        loc))
