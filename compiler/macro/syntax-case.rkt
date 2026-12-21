#lang racket/base

;; Host-backed `syntax-case`, `with-syntax`, and `syntax`.
;;
;; The generated code is ordinary phase code.  Pattern-variable bindings are
;; ordinary lexical `let` bindings; the visible binding alist is threaded
;; lexically through the internal `#%syntax-bindings` form instead of a shared
;; mutable phase global.

(provide transformer-syntax-case
         transformer-with-syntax
         transformer-syntax)

(require racket/list
         "../common/api.rkt"
         "context.rkt"
         "../common/error.rkt"
         "syntax-pattern.rkt")

(struct clause (pattern pvars fender body) #:transparent)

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

(define (make-bindings-alist pvars loc)
  (introduced-form 'list
        (for/list ([pv (in-list pvars)])
          (introduced-form 'cons
                (list (quote-form (stx-e pv) loc) pv)
                loc))
        loc))

(define (let-form bindings body loc)
  (introduced-form 'let (cons (datum->syntax bindings) body) loc))

(define (current-syntax-bindings-id)
  (define ctx (current-expansion-context))
  (and ctx (ectx-syntax-bindings-id ctx)))

(define (bindings-expr pvars loc)
  (define outer (current-syntax-bindings-id))
  (define own (make-bindings-alist pvars loc))
  (cond
    [(null? pvars) (or outer (quote-form '() loc))]
    [outer (introduced-form 'append (list own outer) loc)]
    [else own]))

;; ---------------------------------------------------------------------------
;; clause compilation

(define (parse-clause cl lit-syms loc)
  (define els (stx->list cl))
  (unless (and els (>= (length els) 2))
    (raise-syntax-error 'syntax-case "expected (pattern body ...)" cl))
  (define pat (car els))
  (define rest (cdr els))
  (define fender (and (>= (length rest) 2) (car rest)))
  (define body (if fender (cdr rest) rest))
  (define pvars (pattern-var-ids pat lit-syms))
  (define syms (map stx-e pvars))
  (unless (= (length syms) (length (remove-duplicates syms)))
    (raise-syntax-error 'syntax-case "duplicate pattern variable" pat))
  (clause pat pvars fender body))

(define (compile-clauses clauses tmp lits loc)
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
                   (quote-syntax-form lits loc))
             loc))
     (define body (clause-body cl))
     (define fender (clause-fender cl))
     (define next (compile-clauses (cdr clauses) tmp lits loc))
     (define pvars (clause-pvars cl))
     (define body-expr (begin-form body loc))
     (define checked-expr
       (if fender
           ;; Both fender and body are inside the same lexical syntax bindings.
           (introduced-form 'if (list fender body-expr next) loc)
           body-expr))
     (define body-form
       (introduced-form '#%syntax-bindings
             (list (bindings-expr pvars loc) checked-expr)
             loc))
     (define then
       (if (null? pvars)
           body-form
           (let*
             ([pv-bindings
               (for/list ([pv (in-list pvars)])
                 (list pv
                       (introduced-form 'syntax-case-ref
                             (list b (quote-form (stx-e pv) loc))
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
  (define lit-syms (map stx-e lit-list))
  (define loc (stx-srcloc stx))
  (define clauses
    (for/list ([cl (in-list (cdddr els))])
      (parse-clause cl lit-syms loc)))
  (define tmp (fresh-syntax-symbol 'sc-stx))
  (let-form
   (list (list tmp stx-expr))
   (list (compile-clauses clauses tmp lits loc))
   loc))

(define (transformer-syntax stx)
  (define els (stx->list stx))
  (unless (and els (= (length els) 2))
    (raise-syntax-error 'syntax "expected (syntax template)" stx))
  (define loc (stx-srcloc stx))
  (define env-id (current-syntax-bindings-id))
  (define bindings-expr* (or env-id (quote-form '() loc)))
  (introduced-form 'syntax-case-template
        (list (quote-syntax-form (cadr els) loc)
              bindings-expr*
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
