#lang racket/base
(require "../types/api.rkt")

;; Host-backed `syntax-case`, `with-syntax`, and `syntax`.
;;
;; All three are phase-1 macros.  `syntax-case` expands into ordinary phase-1
;; code:
;;
;;   (let ((tmp stx-expr))
;;     (let ((b (syntax-case-match (quote-syntax pat) tmp (quote-syntax lits))))
;;       (if b
;;           (let ((pv (syntax-case-ref b 'pv)) ...)
;;             (let ((old #%syntax-case-bindings))
;;               (set! #%syntax-case-bindings
;;                     (append (list (cons 'pv pv) ...) old))
;;               (let ((result body ...))
;;                 (set! #%syntax-case-bindings old)
;;                 result)))
;;           ...next clause...)))
;;
;; Pattern variables are ordinary phase-1 `let` bindings.  The phase-1 global
;; `#%syntax-case-bindings` holds the current pattern-variable alist; nested
;; `syntax-case`/`with-syntax` forms prepend their bindings and restore the old
;; value around their bodies.
;;
;; `(syntax tmpl)` is a separate phase-1 macro that reads that alist and calls
;; `syntax-case-template`.  This makes outer pattern variables visible inside
;; nested `with-syntax` forms without rewriting bodies.
;;
;; Supported subset:
;;   - literals, `_`, datum patterns, proper/improper lists, vectors
;;   - one ellipsis level per pattern/template list
;;   - multiple clauses
;;   - `(syntax tmpl)` in any transformer body
;;
;; Not yet supported:
;;   - fenders
;;   - nested ellipsis in templates
;;   - `quasisyntax`

(provide transformer-syntax-case
         transformer-with-syntax
         transformer-syntax)

(require racket/list
         "../common/api.rkt"
         "../common/api.rkt"
         "syntax-pattern.rkt")

(struct clause (pattern pvars body) #:transparent)

(define case-counter 0)
(define (fresh-id base)
  (begin0 (datum->syntax #f (string->symbol (format "~a~a" base case-counter)))
          (set! case-counter (add1 case-counter))))

;; The well-known phase-1 variable holding the current pattern bindings.
(define (bindings-id)
  (datum->syntax #f '#%syntax-case-bindings))

;; ---------------------------------------------------------------------------
;; form construction

(define (make-form head . args)
  (datum->syntax #f (cons head args)))

(define (quote-datum d)
  (make-form 'quote d))

(define (quote-syntax-form s)
  (make-form 'quote-syntax s))

(define (make-begin body)
  (cond
    [(null? body) (make-form 'begin)]
    [(null? (cdr body)) (car body)]
    [else (datum->syntax #f (cons 'begin body))]))

(define (make-bindings-alist pvars)
  (datum->syntax #f
                 (cons 'list
                       (for/list ([pv (in-list pvars)])
                         (make-form 'cons
                                    (quote-datum (stx-e pv))
                                    pv)))))

;; ---------------------------------------------------------------------------
;; clause compilation

(define (parse-clause cl lit-syms)
  (define els (stx->list cl))
  (unless (and els (>= (length els) 2))
    (error 'syntax-case "expected (pattern body ...)"))
  (define pat (car els))
  (define body (cdr els))
  (define pvars (pattern-var-ids pat lit-syms))
  (define syms (map stx-e pvars))
  (unless (= (length syms) (length (remove-duplicates syms)))
    (error 'syntax-case "duplicate pattern variable"))
  (clause pat pvars body))

(define (compile-clauses clauses tmp lits)
  (cond
    [(null? clauses)
     (make-form 'raise-syntax-error
                (quote-datum 'syntax-case)
                (datum->syntax #f "no matching syntax-case pattern")
                tmp)]
    [else
     (define cl (car clauses))
     (define b (fresh-id 'sc-b))
     (define match-call
       (make-form 'syntax-case-match
                  (quote-syntax-form (clause-pattern cl))
                  tmp
                  (quote-syntax-form lits)))
     (define body (clause-body cl))
     (define then
       (if (null? (clause-pvars cl))
           (make-begin body)
           (let* ([pvars (clause-pvars cl)]
                  [pv-bindings
                   (for/list ([pv (in-list pvars)])
                     (list pv
                           (make-form 'syntax-case-ref
                                      b
                                      (quote-datum (stx-e pv)))))]
                  [old (fresh-id 'sc-old)]
                  [result (fresh-id 'sc-result)]
                  [merged
                   (make-form 'append
                              (make-bindings-alist pvars)
                              old)]
                  [body-expr (make-begin body)])
             (make-form
              'let
              (datum->syntax #f pv-bindings)
              (make-form
               'let
               (datum->syntax #f (list (list old (bindings-id))))
               (make-form 'set! (bindings-id) merged)
               (make-form 'let
                          (datum->syntax #f (list (list result body-expr)))
                          (make-form 'set! (bindings-id) old)
                          result))))))
     (make-form 'let
                (datum->syntax #f (list (list b match-call)))
                (make-form 'if
                           b
                           then
                           (compile-clauses (cdr clauses) tmp lits)))]))

;; ---------------------------------------------------------------------------
;; public transformers

(define (transformer-syntax-case stx)
  (define els (stx->list stx))
  (unless (and els (>= (length els) 4))
    (error 'syntax-case
           "expected (syntax-case expr (lit ...) (pattern body ...) ...)"))
  (define stx-expr (cadr els))
  (define lits (caddr els))
  (define lit-list (stx->list lits))
  (unless lit-list
    (error 'syntax-case "literal list must be a proper list"))
  (define lit-syms (map stx-e lit-list))
  (define clauses
    (for/list ([cl (in-list (cdddr els))]) (parse-clause cl lit-syms)))
  (define tmp (fresh-id 'sc-stx))
  (define body (compile-clauses clauses tmp lits))
  (make-form 'let
             (datum->syntax #f (list (list tmp stx-expr)))
             body))

(define (transformer-syntax stx)
  (define els (stx->list stx))
  (unless (and els (= (length els) 2))
    (error 'syntax "expected (syntax template)"))
  (make-form 'syntax-case-template
             (quote-syntax-form (cadr els))
             (bindings-id)
             (quote-syntax-form stx)))

(define (transformer-with-syntax stx)
  (define els (stx->list stx))
  (unless (and els (>= (length els) 3))
    (error 'with-syntax
           "expected (with-syntax ((pattern expr) ...) body ...)"))
  (define bindings (stx->list (cadr els)))
  (unless bindings
    (error 'with-syntax "binding list must be a proper list"))
  (define pats '())
  (define exprs '())
  (for ([b (in-list bindings)])
    (define bels (stx->list b))
    (unless (and bels (= (length bels) 2))
      (error 'with-syntax "expected (pattern expr)"))
    (set! pats (cons (car bels) pats))
    (set! exprs (cons (cadr bels) exprs)))
  (define pats* (reverse pats))
  (define exprs* (reverse exprs))
  ;; Evaluate the expressions at phase 1, then turn the resulting list of
  ;; syntax objects into a syntax list.  `datum->syntax` preserves the nested
  ;; syntax objects, so the matches see their original scopes.
  (define list-expr
    (make-form 'datum->syntax
               (quote-syntax-form stx)
               (datum->syntax #f (cons 'list exprs*))))
  (define pat-list (datum->syntax stx pats*))
  (define clause (datum->syntax stx (cons pat-list (cddr els))))
  (make-form 'syntax-case
             list-expr
             (datum->syntax #f '())
             clause))
