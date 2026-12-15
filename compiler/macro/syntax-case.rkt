#lang racket/base

;; Host-backed `syntax-case`, `with-syntax`, and `syntax`.
;;
;; The generated code is ordinary phase code.  Pattern variables are bound
;; with `let`; the current pattern-variable alist is kept in the phase
;; global `#%syntax-case-bindings` so that nested `with-syntax` / `syntax`
;; forms can see outer variables.
;;
;; Supported subset:
;;   - literals, `_`, datum patterns, proper/improper lists, vectors
;;   - one ellipsis level per pattern/template list
;;   - multiple clauses
;;   - `(syntax tmpl)` in transformer bodies
;;
;; Not yet:
;;   - fenders
;;   - nested ellipsis in templates
;;   - quasisyntax

(provide transformer-syntax-case
         transformer-with-syntax
         transformer-syntax)

(require racket/list
         "../common/api.rkt"
         "context.rkt"
         "../common/error.rkt"
         "syntax-pattern.rkt")

(struct clause (pattern pvars fender body) #:transparent)

(define case-counter 0)
(define (fresh-id base)
  (begin0 (datum->syntax #f (string->symbol (format "~a~a" base case-counter)))
          (set! case-counter (add1 case-counter))))

(define (bindings-id)
  (datum->syntax #f '#%syntax-case-bindings))

;; ---------------------------------------------------------------------------
;; form construction

(define (as-syntax d)
  (if (stx? d) d (datum->syntax #f d)))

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
  (introduced-form 'let (cons (datum->syntax #f bindings) body) loc))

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
                 (datum->syntax #f "no matching syntax-case pattern")
                 tmp)
           loc)]
    [else
     (define cl (car clauses))
     (define b (fresh-id 'sc-b))
     (define match-call
       (introduced-form 'syntax-case-match
             (list (quote-syntax-form (clause-pattern cl) loc)
                   tmp
                   (quote-syntax-form lits loc))
             loc))
     (define body (clause-body cl))
     (define fender (clause-fender cl))
     (define next (compile-clauses (cdr clauses) tmp lits loc))
     (define then
       (if (null? (clause-pvars cl))
           (if fender
               (introduced-form 'if (list fender (begin-form body loc) next) loc)
               (begin-form body loc))
           (let* ([pvars (clause-pvars cl)]
                  [pv-bindings
                   (for/list ([pv (in-list pvars)])
                     (list pv
                           (introduced-form 'syntax-case-ref
                                 (list b (quote-form (stx-e pv) loc))
                                 loc)))]
                  [old (fresh-id 'sc-old)]
                  [result (fresh-id 'sc-result)]
                  [merged
                   (introduced-form 'append
                         (list (make-bindings-alist pvars loc) old)
                         loc)]
                  [body-expr (begin-form body loc)]
                  [restore-next
                   (introduced-form 'begin
                         (list (introduced-form 'set! (list (bindings-id) old) loc)
                               next)
                         loc)]
                  [body-result
                   (let-form
                    (list (list result body-expr))
                    (list (introduced-form 'set! (list (bindings-id) old) loc)
                          result)
                    loc)]
                  [after-fender
                   (if fender
                       (introduced-form 'if (list fender body-result restore-next) loc)
                       body-result)])
             (let-form
              pv-bindings
              (list
               (let-form
                (list (list old (bindings-id)))
                (list
                 (introduced-form 'set! (list (bindings-id) merged) loc)
                 after-fender)
                loc))
              loc))))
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
  (define tmp (fresh-id 'sc-stx))
  (let-form
   (list (list tmp stx-expr))
   (list (compile-clauses clauses tmp lits loc))
   loc))

(define (transformer-syntax stx)
  (define els (stx->list stx))
  (unless (and els (= (length els) 2))
    (raise-syntax-error 'syntax "expected (syntax template)" stx))
  (define loc (stx-srcloc stx))
  (introduced-form 'syntax-case-template
        (list (quote-syntax-form (cadr els) loc)
              (bindings-id)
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
                (datum->syntax #f (cons 'list exprs*)))
          loc))
  (define pat-list (datum->syntax stx pats*))
  (define clause (datum->syntax stx (cons pat-list (cddr els))))
  (introduced-form 'syntax-case
        (list list-expr
              (datum->syntax #f '())
              clause)
        loc))
