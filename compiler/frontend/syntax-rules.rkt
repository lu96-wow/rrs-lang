#lang racket/base
(require "../types/api.rkt")

;; A host-backed boot-0 prototype for `syntax-rules`.
;;
;; `syntax-rules` itself is a phase-1 macro that rewrites
;;
;;   (syntax-rules (lit ...) (pattern template) ...)
;;
;; into
;;
;;   (syntax-rules-impl (quote-syntax <the original form>))
;;
;; `syntax-rules-impl` is a phase-1 primitive that compiles the rules once and
;; returns the actual transformer procedure.  This is a host bootstrap, not the
;; eventual in-language boot-0; it keeps the semantics small and explicit while
;; exercising the same P1 surface.
;;
;; Supported subset:
;;   - literal identifiers
;;   - `_`
;;   - datum patterns (numbers, strings, chars, booleans, bytes)
;;   - proper and improper list patterns
;;   - vector patterns
;;   - one ellipsis level per pattern/template list
;;
;; Not yet supported:
;;   - custom ellipsis identifier
;;   - nested ellipsis in templates
;;   - `(... ...)` escape

(provide make-syntax-rules-transformer
         match-syntax
         expand-template)

(require racket/list
         "../common/api.rkt"
         "../common/api.rkt"
         "initial-env.rkt"
         "expand.rkt"
         "syntax-pattern.rkt")

(struct rule (pattern template) #:transparent)

;; ---------------------------------------------------------------------------
;; matching

(define (match-rule pattern form lits lit-syms cmp)
  (define pe (stx-e pattern))
  (define fe (stx-e form))
  (and (pair? pe)
       (pair? fe)
       ;; The first element is the macro keyword and is ignored.
       (match-list (cdr pe) (cdr fe) lits lit-syms cmp)))

;; match-list : syntax × syntax -> bindings | #f
;; Both arguments are syntax objects representing (possibly improper) lists.
(define (match-list pats forms lits lit-syms cmp)
  (define pe (stx-e pats))
  (cond
    [(null? pe)
     (and (null? (stx-e forms)) '())]
    [(pair? pe)
     (define p (car pe))
     (define prest (cdr pe))
     (cond
       [(and (pair? (stx-e prest))
             (ellipsis? (car (stx-e prest))))
        (define rest (cdr (stx-e prest))) ; skip the ellipsis
        (let loop ([n 0])
          (cond
            [(> n (syntax-list-length forms)) #f]
            [else
             (let ([b (match-repeated p (syntax-list-take forms n)
                                      lits lit-syms cmp)])
               (or (and b
                        (let ([b2 (match-list rest (syntax-list-drop forms n)
                                              lits lit-syms cmp)])
                          (and b2 (append b b2))))
                   (loop (add1 n))))]))]
       [else
        (and (pair? (stx-e forms))
             (let ([b1 (match-pattern p (car (stx-e forms)) lits lit-syms cmp)]
                   [b2 (match-list prest (cdr (stx-e forms))
                                   lits lit-syms cmp)])
               (and b1 b2 (append b1 b2))))])]
    [else
     (match-pattern pats forms lits lit-syms cmp)]))

(define (match-repeated p forms lits lit-syms cmp)
  (define vars (pattern-vars-syms p lit-syms))
  (let loop ([fs forms]
             [acc (for/hash ([v (in-list vars)]) (values v '()))])
    (if (null? fs)
        (hash->list acc)
        (let ([b (match-pattern p (car fs) lits lit-syms cmp)])
          (and b
               (loop (cdr fs)
                     (for/fold ([acc acc]) ([pr (in-list b)])
                       (hash-update acc (car pr)
                                    (lambda (old) (append old (list (cdr pr))))
                                    '()))))))))

(define (match-pattern pat form lits lit-syms cmp)
  (cond
    [(identifier? pat)
     (cond
       [(eq? (stx-e pat) '_) '()]
       [(memq (stx-e pat) lit-syms)
        (and (identifier? form) (cmp pat form) '())]
       [else (list (cons (stx-e pat) form))])]
    [(null? (stx-e pat))
     (and (null? (stx-e form)) '())]
    [(pair? (stx-e pat))
     (and (pair? (stx-e form))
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
       (let ([s (stx-e t)])
         (if (and (not (eq? s '...)) (assq s bindings))
             (cons s acc)
             acc))]
      [(pair? (stx-e t))
       (let-values ([(elems tail) (split-syntax-list t)])
         (append (append* (for/list ([e (in-list elems)]) (loop e '())))
                 (loop tail '())))]
      [(vector? (stx-e t))
       (append* (for/list ([e (in-list (vector->list (stx-e t)))]) (loop e '())))]
      [else acc])))

(define (ellipsis-length tmpl bindings)
  (define vars (template-vars tmpl bindings))
  (define lens
    (for/list ([v (in-list vars)]
               #:when (list? (cdr (assq v bindings))))
      (length (cdr (assq v bindings)))))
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

(define (bindings-at tmpl bindings i)
  (define vars (template-vars tmpl bindings))
  (for/list ([b (in-list bindings)])
    (cond
      [(and (memq (car b) vars) (list? (cdr b)))
       (cons (car b) (list-ref (cdr b) i))]
      [else b])))

(define (expand-elements elems bindings defctx)
  (cond
    [(null? elems) '()]
    [(and (pair? (cdr elems)) (ellipsis? (cadr elems)))
     (let* ([sub (car elems)]
            [rest (cddr elems)]
            [n (ellipsis-length sub bindings)])
       (append
        (for/list ([i (in-range n)])
          (expand-template sub (bindings-at sub bindings i) defctx))
        (expand-elements rest bindings defctx)))]
    [else
     (cons (expand-template (car elems) bindings defctx)
           (expand-elements (cdr elems) bindings defctx))]))

(define (expand-template tmpl bindings defctx)
  (cond
    [(identifier? tmpl)
     (let ([sym (stx-e tmpl)]
           [b (assq (stx-e tmpl) bindings)])
       (cond
         [b
          (let ([v (cdr b)])
            (if (list? v)
                (raise-syntax-error 'syntax-rules
                                    "pattern variable used outside ellipsis"
                                    tmpl)
                v))]
         [(eq? sym '...)
          (raise-syntax-error 'syntax-rules "misplaced ellipsis" tmpl)]
         [else (datum->syntax defctx sym)]))]
    [(null? (stx-e tmpl)) (datum->syntax defctx '())]
    [(pair? (stx-e tmpl))
     (let-values ([(elems tail) (split-syntax-list tmpl)])
       (let* ([expanded (expand-elements elems bindings defctx)]
              [tail* (if (null? (stx-e tail))
                         '()
                         (expand-template tail bindings defctx))])
         (datum->syntax defctx
                        (let build ([xs expanded])
                          (if (null? xs)
                              tail*
                              (cons (car xs) (build (cdr xs))))))))]
    [(vector? (stx-e tmpl))
     (datum->syntax defctx
                    (list->vector
                     (expand-elements (vector->list (stx-e tmpl))
                                      bindings defctx)))]
    [else (datum->syntax defctx (stx-e tmpl))]))

;; Full-pattern matching used by `syntax-case` (the keyword is part of the
;; pattern, unlike `syntax-rules`).
(define (match-syntax pattern form lits)
  (define ctx (or (current-expansion-context)
                  (error 'syntax-case-match "no active expansion context")))
  (define lit-syms
    (let ([lst (stx->list lits)])
      (unless lst
        (raise-syntax-error 'syntax-case-match "literal list must be proper" lits))
      (map stx-e lst)))
  (define cmp
    (lambda (a b)
      (free-identifier=? a b (ectx-phase ctx) 'all
                         (initial-lookup (ectx-env ctx)))))
  (match-list pattern form lits lit-syms cmp))

;; ---------------------------------------------------------------------------
;; rule compilation

(define (make-syntax-rules-transformer rules-stx)
  (define els (stx->list rules-stx))
  (unless (and els (>= (length els) 3))
    (raise-syntax-error 'syntax-rules
                        "expected (syntax-rules (lit ...) (pattern template) ...)"
                        rules-stx))
  (define lits-stx (cadr els))
  (define lits (stx->list lits-stx))
  (unless lits
    (raise-syntax-error 'syntax-rules "expected a proper literal list" lits-stx))
  (define lit-syms (map stx-e lits))
  (define rules
    (for/list ([r (in-list (cddr els))])
      (let* ([rels (stx->list r)]
             [_ (unless (and rels (= (length rels) 2))
                  (raise-syntax-error 'syntax-rules
                                      "expected (pattern template)"
                                      r))]
             [pat (car rels)]
             [tmpl (cadr rels)]
             [pe (stx-e pat)]
             [_ (unless (pair? pe)
                  (raise-syntax-error 'syntax-rules
                                      "pattern must start with a keyword"
                                      pat))]
             [vars (pattern-vars-syms (cdr pe) lit-syms)]
             [_ (unless (= (length vars) (length (remove-duplicates vars)))
                  (raise-syntax-error 'syntax-rules
                                      "duplicate pattern variable"
                                      pat))])
        (rule pat tmpl))))
  (lambda (stx)
    (define ctx (or (current-expansion-context)
                    (error 'syntax-rules "no active expansion context")))
    (define cmp
      (lambda (a b)
        (free-identifier=? a b (ectx-phase ctx) 'all
                           (initial-lookup (ectx-env ctx)))))
    (let loop ([rs rules])
      (cond
        [(null? rs)
         (raise-syntax-error 'syntax-rules
                             "no matching syntax-rules pattern"
                             stx)]
        [else
         (let* ([r (car rs)]
                [b (match-rule (rule-pattern r) stx lits lit-syms cmp)])
           (if b
               (expand-template (rule-template r) b rules-stx)
               (loop (cdr rs))))]))))
