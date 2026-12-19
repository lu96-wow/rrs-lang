#lang racket/base

;; rt module form classification, normalization, and type dependency scanning.

(provide
 normalize-rt-module-forms
 effective-module-forms
 form-function-header
 form-variable-decl
 form-const-decl
 boundary-export-form?
 type-form?
 protocol-form?
 type-form-deps
 reserved-user-name?
 reject-user-internal-define!)

(require racket/list
         racket/match
         racket/string
         "../../../common/api.rkt"
         "../names.rkt"
         "../errors.rkt")

;; ---------------------------------------------------------------------------
;; syntax utilities

(define (reserved-user-name? id)
  (and (identifier? id)
       (string-prefix? (symbol->string (stx-e id)) "#%")))

(define (formal-shape? f)
  (match (syntax-list-elements f)
    [(list _ v) (identifier? v)]
    [_ #f]))

;; `define-var` / `define-fun` are internal forms produced by surface
;; normalization.  User source must use `define` instead.
(define (reject-user-internal-define! f [who 'rt-declare])
  (define head (syntax-head-symbol f))
  (when (memq head '(define-var define-fun))
    (rt-fail who
             (format "~a is an internal form; use define" head)
             (stx->datum f)
             (and (stx? f) (stx-srcloc f)))))

(define (normalize-lambda-ptr-form f)
  (define e (syntax-list-elements f))
  (if (and e (eq? (stx-e (car e)) 'lambda-ptr)
           (= 3 (length e))
           (identifier? (cadr e))
           (identifier? (caddr e)))
      (let* ([loc (stx-srcloc f)]
             [scopes (stx-scopes f)]
             [name (cadr e)]
             [target (caddr e)]
             [head (datum->syntax f 'lambda-ptr)]
             [type-form (make-rt-syntax-list (list head target) loc scopes
                                             (stx-props f))]
             [init-form type-form]
             [binding (make-rt-syntax-list (list type-form name) loc scopes)])
        (make-rt-syntax-list
         (list (datum->syntax f 'define-var) binding init-form)
         loc scopes))
      f))

(define (normalize-rt-module-forms forms)
  (for/list ([f (in-list forms)])
    (define f0 (strip-replace f))
    (reject-user-internal-define! f0 'rt-parse)
    (normalize-lambda-ptr-form f0)))

;; Module-level effective definitions: `(replace form)` removes previously
;; collected local definitions in the same namespace/spelling before adding the
;; replacement.  Protocol forms keep their original projection in the macro
;; module; this pass only needs the effective language declarations.
(define (effective-module-forms raw-forms)
  (define (form-key f)
    (cond
      [(type-form? f)
       (define te (syntax-list-elements f))
       (and te (pair? (cdr te)) (identifier? (cadr te))
            (cons 'type (stx-e (cadr te))))]
      [else
       (define h (form-function-header f))
       (cond
         [h (and (identifier? (cadr h))
                 (cons 'value (stx-e (cadr h))))]
         [else
          (define c (form-const-decl f))
          (cond
            [c (and (identifier? (cadr c))
                    (cons 'value (stx-e (cadr c))))]
            [else
             (define v (form-variable-decl f))
             (and v (identifier? (cadr v))
                  (cons 'value (stx-e (cadr v))))])])]))
  (define (walk f replace?)
    (define e (syntax-list-elements f))
    (cond
      [(and e (eq? (stx-e (car e)) 'replace) (= (length e) 2))
       (walk (cadr e) #t)]
      [(and e (eq? (stx-e (car e)) 'begin))
       (append* (for/list ([x (in-list (cdr e))]) (walk x replace?)))]
      [else
       (define f0 (strip-replace f))
       (reject-user-internal-define! f0 'rt-declare)
       (define f* (normalize-lambda-ptr-form f0))
       (list (list f* replace? (form-key f*)))]))
  (define entries
    (for/fold ([acc '()]) ([f (in-list raw-forms)])
      (for/fold ([acc acc]) ([ent (in-list (walk f #f))])
        (define replace? (cadr ent))
        (define key (caddr ent))
        (if (and replace? key)
            (append (filter (lambda (old)
                              (not (equal? (caddr old) key)))
                            acc)
                    (list ent))
            (append acc (list ent))))))
  (map car entries))

;; ---------------------------------------------------------------------------
;; form classification

;; Returns (fun-header name-id formals ret body) or #f.
;; formals are syntax list elements `(type name)`.
(define (form-function-header f)
  (define e (syntax-list-elements f))
  (define (mk name-id formals ret body)
    (list 'header name-id formals ret body))
  (case (syntax-head-symbol f)
    [(define-fun)
     ;; (define-fun (name ((τ x) ...)) τ body ...)
     (match e
       [(list _ sig ret body ...)
        (match (syntax-list-elements sig)
          [(list name-id formals)
           (define formals* (syntax-list-elements formals))
           (and (identifier? name-id)
                formals*
                (andmap formal-shape? formals*)
                (mk name-id formals* ret body))]
          [_ #f])]
       [_ #f])]
    [(define)
     (match e
       [(list _ target rest ...)
        (cond
          [(identifier? target)
           (match rest
             [(list lam)
              (define le (syntax-list-elements lam))
              (if (and le (eq? (stx-e (car le)) 'lambda) (>= (length le) 4)
                       (list? (syntax-list-elements (cadr le)))
                       (andmap formal-shape? (syntax-list-elements (cadr le))))
                  (mk target (syntax-list-elements (cadr le)) (caddr le) (cdddr le))
                  #f)]
             [_ #f])]
          [else
           (define te (syntax-list-elements target))
           (if (and te (identifier? (car te))
                    (andmap formal-shape? (cdr te))
                    (pair? rest))
               (mk (car te) (cdr te) (car rest) (cdr rest))
               #f)])]
       [_ #f])]
    [else #f]))

;; Returns (kind name-id type-syntax init-syntax) where kind is `define-var`.
(define (form-variable-decl f)
  (case (syntax-head-symbol f)
    [(define-var)
     (define e (syntax-list-elements f))
     (match e
       [(list _ bform init ...)
        (match (syntax-list-elements bform)
          [(list t name) (and (identifier? name)
                              (list 'var name t (and (pair? init) (car init))))]
          [_ #f])]
       [_ #f])]
    [(define)
     (define e (syntax-list-elements f))
     (match e
       [(list _ target rest ...)
        (cond
          [(identifier? target) #f]
          [else
           (define te (syntax-list-elements target))
           (cond
             [(and te (= 2 (length te)) (identifier? (cadr te)))
              (list 'var (cadr te) (car te) (and (pair? rest) (car rest)))]
             [else #f])])]
       [_ #f])]
    [(lambda-ptr)
     (define e (syntax-list-elements f))
     (and e (= 3 (length e)) (identifier? (cadr e)) (identifier? (caddr e))
          (let ([target (caddr e)])
            (list 'var (cadr e)
                  (datum->syntax f (list 'lambda-ptr target))
                  (datum->syntax f (list 'lambda-ptr target)))))]
    [else #f]))

;; Returns (const name-id type-syntax init-syntax) or #f.
(define (form-const-decl f)
  (case (syntax-head-symbol f)
    [(define-const)
     (match (syntax-list-elements f)
       [(list _ bform init)
        (match (syntax-list-elements bform)
          [(list t name) (and (identifier? name)
                              (list 'const name t init))]
          [_ #f])]
       [_ #f])]
    [else #f]))

(define (boundary-export-form? f)
  (eq? (syntax-head-symbol f) 'boundary-export))

(define (type-form? f)
  (memq (syntax-head-symbol f) '(struct layout-struct)))

(define (protocol-form? f)
  (memq (syntax-head-symbol f) '(require provide replace layout-bind bind-rt-entry)))

;; ---------------------------------------------------------------------------
;; type form dependency scanning

(define (type-expr-identifier-deps t)
  (cond
    [(identifier? t) (list t)]
    [(and (stx? t) (pair? (stx-e t)))
     (define e (syntax-list-elements t))
     (case (and e (stx-e (car e)))
       [(array vector) (match e [(list _ elem _) (type-expr-identifier-deps elem)] [_ '()])]
       [(ptr) (match e [(list _ target) (type-expr-identifier-deps target)] [_ '()])]
       [(lambda-ptr) '()]
       [else '()])]
    [else '()]))

(define (type-form-deps f)
  (define e (syntax-list-elements f))
  (case (and e (stx-e (car e)))
    [(struct)
     (define fields (syntax-list-elements (caddr e)))
     (append* (for/list ([fld (in-list fields)])
                (match (syntax-list-elements fld)
                  [(list _ ftype) (type-expr-identifier-deps ftype)]
                  [_ '()])))]
    [(layout-struct)
     (define opts (cddr e))
     (define fields-form
       (findf (lambda (o)
                (define oe (syntax-list-elements o))
                (and oe (list? (stx-e (car oe)))))
              opts))
     (append* (for/list ([fld (in-list (or (syntax-list-elements fields-form) '()))])
                (match (syntax-list-elements fld)
                  [(list _ ftype _) (type-expr-identifier-deps ftype)]
                  [_ '()]))) ]
    [else '()]))
