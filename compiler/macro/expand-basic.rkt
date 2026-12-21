#lang racket/base

;; Generic macro expansion: syntax rewriting only.
;;
;; This layer does not know module environment, require/provide, or phase
;; evaluation.  It expands macro heads and walks opaque language forms.

(provide expand-head
         apply-transformer
         local-expand
         expand-generic
         resolve-binding
         resolve-head-binding
         (all-from-out "context.rkt")
         (all-from-out "../common/api.rkt")
         (all-from-out "../common/error.rkt"))

(require racket/list
         racket/match
         racket/runtime-path
         "../common/api.rkt"
         "context.rkt"
         "../common/error.rkt"
         "initial-env.rkt"
         "head.rkt")

;; ---------------------------------------------------------------------------
;; basic helpers

(define (initial-lookup* ctx)
  (initial-lookup (ectx-env ctx)))

(define (resolve-binding id ctx [space 'value])
  (resolve (ectx-world ctx) id (ectx-phase ctx) space (initial-lookup* ctx)))

(define (resolve-head-binding id ctx)
  (define mb (resolve-binding id ctx 'macro))
  (cond
    [(eq? mb 'ambiguous) 'ambiguous]
    [(transformer-binding? mb) mb]
    [else (resolve-binding id ctx 'value)]))

(define (transformer-procedure t)
  (if (and (pair? t) (procedure? (cdr t))) (cdr t) t))

(define (local-stop-id? id ctx)
  (define stops (current-local-stop-ids))
  (and stops
       (for/or ([sid (in-list stops)])
         (and (identifier? sid)
              (free-identifier=? (ectx-world ctx) id sid (ectx-phase ctx) 'all
                                 (initial-lookup* ctx))))))

;; ---------------------------------------------------------------------------
;; quasiquote template walking
;;
;; `quasiquote` is a scheme reader form, not a macro-frontend core form.  Leave
;; template data opaque while still expanding runtime expressions under
;; `unquote`/`unquote-splicing` at depth 1.  The scheme parser lowers the
;; resulting quasi-template into cons/%append2 expressions.

(define (split-syntax-template s)
  (let loop ([x s] [rev '()])
    (cond
      [(syntax-end? x) (values (reverse rev) #f)]
      [(syntax-pair? x) (loop (syntax-cdr x) (cons (syntax-car x) rev))]
      [else (values (reverse rev) x)])))

(define (rebuild-quasiquote-list orig elems tail depth ctx)
  (define loc (stx-srcloc orig))
  (define scopes (stx-scopes orig))
  (define props (stx-props orig))
  (cond
    [(not tail)
     (syntax-list-rebuild elems loc scopes props)]
    [else
     (define new-tail (expand-generic-quasiquote-template tail depth ctx))
     (for/fold ([out new-tail]) ([x (in-list (reverse elems))])
       (stx (cons x out) scopes loc props))]))

(define (expand-generic-quasiquote-template s depth ctx)
  (define e (stx-e s))
  (cond
    [(vector? e)
     (stx (for/vector ([x (in-vector e)])
            (expand-generic-quasiquote-template x depth ctx))
          (stx-scopes s) (stx-srcloc s) (stx-props s))]
    [else
     (define-values (elems tail) (split-syntax-template s))
     (cond
       [(and (not tail) (null? elems)) s]
       [(and (not tail) (pair? elems))
        (define head (car elems))
        (define head-sym (and (identifier? head) (stx-e head)))
        (cond
          [(and (eq? head-sym 'unquote) (= (length elems) 2))
           (rebuild-quasiquote-list
            s (list head
                    (if (= depth 1)
                        (expand-generic (cadr elems) ctx)
                        (expand-generic-quasiquote-template
                         (cadr elems) (sub1 depth) ctx)))
            #f depth ctx)]
          [(and (eq? head-sym 'unquote-splicing) (= (length elems) 2))
           (rebuild-quasiquote-list
            s (list head
                    (if (= depth 1)
                        (expand-generic (cadr elems) ctx)
                        (expand-generic-quasiquote-template
                         (cadr elems) (sub1 depth) ctx)))
            #f depth ctx)]
          [(and (= depth 1) (>= (length elems) 3)
                (identifier? (list-ref elems (- (length elems) 2)))
                (eq? (stx-e (list-ref elems (- (length elems) 2)))
                     'unquote))
           ;; Reader flattens `(a . ,x)` to `(a unquote x)`; restore the dotted
           ;; unquote interpretation while expanding only the expression.
           (define n (length elems))
           (define prefix (take elems (- n 2)))
           (define marker-id (list-ref elems (- n 2)))
           (define expr (list-ref elems (sub1 n)))
           (rebuild-quasiquote-list
            s (append (for/list ([x (in-list prefix)])
                        (expand-generic-quasiquote-template x depth ctx))
                      (list marker-id (expand-generic expr ctx)))
            #f depth ctx)]
          [(and (eq? head-sym 'quasiquote) (= (length elems) 2))
           (rebuild-quasiquote-list
            s (list head
                    (expand-generic-quasiquote-template
                     (cadr elems) (add1 depth) ctx))
            #f depth ctx)]
          [else
           (rebuild-quasiquote-list
            s (for/list ([x (in-list elems)])
                (expand-generic-quasiquote-template x depth ctx))
            #f depth ctx)])]
       [(null? elems) s]
       [else
        ;; improper list: transform head cells and the non-null tail
        (rebuild-quasiquote-list
         s (for/list ([x (in-list elems)])
             (expand-generic-quasiquote-template x depth ctx))
         tail depth ctx)])]))

(define (expand-generic-quasiquote-form s ctx)
  (define els (syntax-list-elements s))
  (if (and els (= (length els) 2))
      (syntax-list-rebuild
       (list (car els)
             (expand-generic-quasiquote-template (cadr els) 1 ctx))
       (stx-srcloc s) (stx-scopes s) (stx-props s))
      s))

;; ---------------------------------------------------------------------------
;; expansion entry

(define (expand-generic s ctx [fuel 10000])
  (when (zero? fuel)
    (raise-syntax-error 'expand "macro expansion does not terminate" s))
  (define e (stx-e s))
  (cond
    [(and (pair? e) (identifier? (car e))
          (local-stop-id? (car e) ctx))
     s]
    [(symbol? e)
     ;; Macro application is an operator-position operation.  A macro name in
     ;; a binding or argument position is just an identifier; the language
     ;; consumer decides whether it is a valid reference.
     s]
    [(pair? e)
     (define head (car e))
     (define head-binding
       (and (identifier? head) (resolve-head-binding head ctx)))
     (cond
       [(transformer-binding? head-binding)
        (expand-generic
         (apply-transformer (binding-payload head-binding) s ctx)
         ctx (sub1 fuel))]
       [(core-form-binding? head-binding)
        (expand-generic-core (binding-payload head-binding) s ctx)]
       [(and (identifier? head)
             (eq? (stx-e head) 'quasiquote)
             (not head-binding))
        (expand-generic-quasiquote-form s ctx)]
       [else (expand-generic-list s ctx)])]
    [(vector? e)
     (stx (for/vector ([x (in-vector e)]) (expand-generic x ctx))
          (stx-scopes s) (stx-srcloc s) (stx-props s))]
    [else s]))

(define (expand-generic-list s ctx)
  (cond
    [(syntax-end? s) s]
    [else
     (define e (stx-e s))
     (cond
       [(pair? e)
        (stx (cons (expand-generic (car e) ctx)
                   (expand-generic-list (cdr e) ctx))
             (stx-scopes s) (stx-srcloc s) (stx-props s))]
       [else (expand-generic s ctx)])]))

(define (expand-generic-core tag s ctx)
  (case tag
    [(quote quote-syntax #%datum) s]
    [(begin)
     (define els (syntax-list-elements s))
     (unless els (raise-syntax-error 'begin "malformed begin" s))
     (make-form-syntax 'begin (stx-srcloc s) (stx-scopes s)
                       (for/list ([x (in-list (cdr els))])
                         (expand-generic x ctx)))]
    [(#%define-values)
     (raise-syntax-error '#%define-values
                         "definition is only valid at module/top level" s)]
    [(#%define-syntaxes)
     (raise-syntax-error '#%define-syntaxes
                         "local macros are not supported; define the macro at module top level"
                         s)]
    [(begin-for-syntax)
     (raise-syntax-error 'begin-for-syntax
                         "begin-for-syntax is only valid at module/top level" s)]
    [(module)
     (raise-syntax-error 'module "nested modules are not supported" s)]
    [(require provide replace layout-bind bind-rt-entry)
     (raise-syntax-error 'module
                         (format "~a is only valid at module top level" tag)
                         s)]
    [else
     (raise-syntax-error 'expand (format "unknown generic core form: ~a" tag) s)]))

;; Expand only macro heads.  Language forms are left alone.
(define (expand-head s ctx)
  (let loop ([s s] [fuel 10000])
    (when (zero? fuel)
      (raise-syntax-error 'expand "macro expansion does not terminate" s))
    (define e (stx-e s))
    (if (and (pair? e) (identifier? (car e)))
        (let ([b (resolve-head-binding (car e) ctx)])
          (if (transformer-binding? b)
              (loop (apply-transformer (binding-payload b) s ctx) (sub1 fuel))
              s))
        s)))

;; ---------------------------------------------------------------------------
;; macro application

(define (apply-transformer t s ctx)
  (define proc (transformer-procedure t))
  (unless (procedure? proc)
    (raise-syntax-error 'expand "macro transformer is not a procedure" s))
  (define intro (new-scope (ectx-world ctx) 'macro))
  (define in (flip-syntax-scope s intro))
  (define out
    (parameterize ([current-expansion-context ctx]
                   [current-introduction-scopes
                    (cons intro (ectx-intro ctx))])
      (proc in)))
  (unless (stx? out)
    (raise-syntax-error 'expand "macro transformer returned a non-syntax value" s))
  (define out* (flip-syntax-scope out intro))
  (stx-track-origin out* s))

(define-runtime-path expand-path "expand.rkt")

(define (local-expand s ctx [stop-ids #f])
  (parameterize ([current-local-stop-ids stop-ids])
    ;; Resolve dynamically to avoid a module cycle with phase-expand.rkt.
    (define full-expand (dynamic-require expand-path 'expand))
    (full-expand s ctx)))

