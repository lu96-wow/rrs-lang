#lang racket/base

;; Host-backed `syntax-rules` transformer compiler.
;;
;; Supported:
;;   - literal identifiers, `_`
;;   - datum patterns, proper/improper lists, vectors
;;   - ellipsis repetition, including nested lists via tagged repeat bindings
;;   - custom ellipsis identifier
;;   - (... ...) escape in templates

(provide make-syntax-rules-transformer
         match-syntax
         expand-template)

(require racket/list
         "../common/api.rkt"
         "../common/diagnostics.rkt"
         "../common/error.rkt"
         "context.rkt"
         "initial-env.rkt"
         "syntax-pattern.rkt")

(struct rule (pattern template) #:transparent)

;; The ellipsis identifier is usually `...`, but syntax-rules allows a
;; custom one.  It is parameterized while a transformer is running.
(define current-ellipsis (make-parameter '...))

;; ---------------------------------------------------------------------------
;; matching

(define (match-rule pattern form lits lit-syms cmp)
  (define pe (stx-e pattern))
  (define fe (stx-e form))
  (and (pair? pe)
       (pair? fe)
       (match-list (cdr pe) (cdr fe) lits lit-syms cmp)))

(define (make-form-spine elems tail ctx)
  (define scopes (stx-scopes ctx))
  (define loc (stx-srcloc ctx))
  (define props (stx-props ctx))
  (for/fold ([out tail]) ([x (in-list (reverse elems))])
    (stx (cons x out) scopes loc props)))

(define (match-list pats forms lits lit-syms cmp)
  (define pe (stx-e pats))
  (cond
    [(null? pe)
     (and (syntax-end? forms) '())]
    [(pair? pe)
     (define p (car pe))
     (define prest (cdr pe))
     (cond
       [(and (pair? (stx-e prest))
             (ellipsis? (car (stx-e prest)) (current-ellipsis)))
        (define rest (cdr (stx-e prest)))
        ;; Walk the input spine once and reuse element/tail vectors while
        ;; trying repetition lengths, rather than re-traversing a syntax list
        ;; with take/drop on every attempt.
        (define-values (form-elems form-tail) (split-syntax-list forms))
        (define elems-vec (list->vector form-elems))
        (define total (vector-length elems-vec))
        (define pvars (pattern-vars-syms p lits (current-ellipsis)))
        (let loop ([n 0] [prefix-rev '()])
          (cond
            [(> n total) #f]
            [else
             (define prefix (reverse prefix-rev))
             (define b
               (match-repeated p prefix pvars lits lit-syms cmp))
             (if b
                 (let* ([remaining-elems
                         (for/list ([i (in-range n total)])
                           (vector-ref elems-vec i))]
                        [remaining (make-form-spine remaining-elems form-tail forms)]
                        [b2 (match-list rest remaining lits lit-syms cmp)])
                   (if b2
                       (append b b2)
                       (loop (add1 n)
                             (if (< n total)
                                 (cons (vector-ref elems-vec n) prefix-rev)
                                 prefix-rev))))
                 (loop (add1 n)
                       (if (< n total)
                           (cons (vector-ref elems-vec n) prefix-rev)
                           prefix-rev)))]))]
       [else
        (if (pair? (stx-e forms))
            (let ([b1 (match-pattern p (car (stx-e forms)) lits lit-syms cmp)]
                  [b2 (match-list prest (cdr (stx-e forms)) lits lit-syms cmp)])
              (and b1 b2 (append b1 b2)))
            #f)])]
    [else
     (match-pattern pats forms lits lit-syms cmp)]))

;; Repeated pattern bindings use an explicit wrapper so repeated matches can
;; never be confused with a single syntax value.
(struct repeat-binding (items) #:transparent)
(define (repeat-value? v) (repeat-binding? v))
(define (repeat-items v) (repeat-binding-items v))

(define (match-repeated p forms pvars lits lit-syms cmp)
  (let loop ([fs forms]
             [acc (for/hash ([v (in-list pvars)])
                    (values v (repeat-binding '())))])
    (if (null? fs)
        (for/list ([pr (in-list (hash->list acc))])
          (define rv (cdr pr))
          (cons (car pr)
                (repeat-binding (reverse (repeat-binding-items rv)))))
        (let ([b (match-pattern p (car fs) lits lit-syms cmp)])
          (and b
               (loop (cdr fs)
                     (for/fold ([acc acc]) ([pr (in-list b)])
                       (define key (car pr))
                       (define value (cdr pr))
                       (hash-update acc key
                                    (lambda (old)
                                      (repeat-binding
                                       (cons value (repeat-binding-items old))))
                                    (repeat-binding '())))))))))

(define (match-pattern pat form lits lit-syms cmp)
  (cond
    [(identifier? pat)
     (cond
       [(eq? (stx-e pat) '_) '()]
       [(memq (stx-e pat) lit-syms)
        (and (identifier? form) (cmp pat form) '())]
       [else (list (cons (stx-e pat) form))])]
    [(syntax-end? pat)
     (and (syntax-end? form) '())]
    [(pair? (stx-e pat))
     ;; A list pattern may match the empty list too; for example `let`'s
     ;; `((x e) ...)` binding-list pattern must accept `()` (zero bindings).
     (and (or (pair? (stx-e form)) (syntax-end? form))
          (match-list pat form lits lit-syms cmp))]
    [(vector? (stx-e pat))
     (and (vector? (stx-e form))
          (match-list (syntax-list-of (vector->list (stx-e pat)) pat)
                      (syntax-list-of (vector->list (stx-e form)) form)
                      lits lit-syms cmp))]
    [else
     (and (not (pair? (stx-e form)))
          (not (vector? (stx-e form)))
          (equal? (stx-e pat) (stx-e form)))]))

;; ---------------------------------------------------------------------------
;; template expansion

(define (template-vars tmpl bindings)
  (let loop ([t tmpl] [acc '()])
    (cond
      [(identifier? t)
       (define s (stx-e t))
       (if (and (not (eq? s (current-ellipsis))) (assq s bindings))
           (cons s acc)
           acc)]
      [(pair? (stx-e t))
       (let-values ([(elems tail) (split-syntax-list t)])
         (append (append* (for/list ([e (in-list elems)]) (loop e '())))
                 (loop tail '())))]
      [(vector? (stx-e t))
       (append* (for/list ([e (in-list (vector->list (stx-e t)))]) (loop e '())))]
      [else acc])))

(define (ellipsis-length tmpl bindings vars)
  (define lens
    (for/list ([v (in-list vars)]
               #:when (repeat-value? (cdr (assq v bindings))))
      (length (repeat-items (cdr (assq v bindings))))))
  (cond
    [(null? lens)
     (raise-syntax-error 'syntax-rules
                         "no pattern variable before ellipsis"
                         tmpl)]
    [(not (apply = lens))
     (raise-syntax-error 'syntax-rules
                         "pattern variables have incompatible ellipsis lengths"
                         tmpl)]
    [else (car lens)]))

(define (bindings-at vars bindings i)
  (for/list ([b (in-list bindings)])
    (cond
      [(and (memq (car b) vars) (repeat-value? (cdr b)))
       (cons (car b) (list-ref (repeat-items (cdr b)) i))]
      [else b])))

(define (expand-elements elems bindings defctx)
  (cond
    [(null? elems) '()]
    ;; (... ...) escapes to a literal ellipsis identifier.
    [(and (pair? elems) (pair? (cdr elems))
          (ellipsis? (car elems) (current-ellipsis))
          (ellipsis? (cadr elems) (current-ellipsis)))
     (cons (datum->syntax/context defctx (current-ellipsis))
           (expand-elements (cddr elems) bindings defctx))]
    [(and (pair? (cdr elems)) (ellipsis? (cadr elems) (current-ellipsis)))
     (define sub (car elems))
     (define rest (cddr elems))
     (define vars (template-vars sub bindings))
     (define n (ellipsis-length sub bindings vars))
     (append
      (for/list ([i (in-range n)])
        (expand-template sub (bindings-at vars bindings i) defctx))
      (expand-elements rest bindings defctx))]
    [else
     (cons (expand-template (car elems) bindings defctx)
           (expand-elements (cdr elems) bindings defctx))]))

(define (expand-template tmpl bindings defctx)
  (cond
    [(identifier? tmpl)
     (define sym (stx-e tmpl))
     (define b (assq sym bindings))
     (cond
       [b
        (define v (cdr b))
        (if (repeat-value? v)
            (raise-syntax-error 'syntax-rules
                                "pattern variable used outside ellipsis"
                                tmpl)
            v)]
       [(eq? sym (current-ellipsis))
        (raise-syntax-error 'syntax-rules "misplaced ellipsis" tmpl)]
       [else (datum->syntax/context defctx sym)])]
    [(syntax-end? tmpl) (datum->syntax/context defctx '())]
    [(pair? (stx-e tmpl))
     (let-values ([(elems tail) (split-syntax-list tmpl)])
       (define expanded (expand-elements elems bindings defctx))
       (define tail*
         (if (syntax-end? tail)
             '()
             (expand-template tail bindings defctx)))
       (datum->syntax/context defctx
                      (let build ([xs expanded])
                        (if (null? xs)
                            tail*
                            (cons (car xs) (build (cdr xs)))))))]
    [(vector? (stx-e tmpl))
     (datum->syntax/context defctx
                    (list->vector
                     (expand-elements (vector->list (stx-e tmpl))
                                      bindings defctx)))]
    [else (datum->syntax/context defctx (stx-e tmpl))]))

;; Full-pattern matching (keyword included), used by syntax-case later.
(define (current-identifier-comparator ctx)
  (lambda (a b)
    (free-identifier=? (ectx-world ctx) a b (ectx-phase ctx) 'all
                       (initial-lookup (ectx-env ctx)))))

(define (match-syntax pattern form lits)
  (define ctx (or (current-expansion-context)
                  (error 'syntax-case-match "no active expansion context")))
  (define lit-list (stx->list lits))
  (unless lit-list
    (raise-syntax-error 'syntax-case-match "literal list must be proper" lits))
  (define lit-syms (map stx-e lit-list))
  (match-list pattern form lits lit-syms (current-identifier-comparator ctx)))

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
      (define vars (pattern-vars-syms (cdr pe) lits ellipsis-sym))
      (unless (= (length vars) (length (remove-duplicates vars)))
        (raise-syntax-error 'syntax-rules "duplicate pattern variable" pat))
      (rule pat tmpl)))

  (lambda (stx)
    (parameterize ([current-ellipsis ellipsis-sym])
      (define ctx (or (current-expansion-context)
                      (error 'syntax-rules "no active expansion context")))
      (define cmp (current-identifier-comparator ctx))
      (let loop ([rs rules])
        (cond
          [(null? rs)
           (raise-syntax-error 'syntax-rules "no matching syntax-rules pattern" stx)]
          [else
           (define r (car rs))
           (define b (match-rule (rule-pattern r) stx lits lit-syms cmp))
           (if b
               (expand-template (rule-template r) b rules-stx)
               (loop (cdr rs)))])))))
