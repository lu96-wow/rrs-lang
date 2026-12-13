#lang racket/base

;; Generic macro expansion: syntax rewriting only.
;;
;; This layer does not know module environment, require/provide, or phase-1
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
  (resolve id (ectx-phase ctx) space (initial-lookup* ctx)))

(define (resolve-head-binding id ctx)
  (define mb (resolve-binding id ctx 'macro))
  (cond
    [(eq? mb 'ambiguous) 'ambiguous]
    [(transformer-binding? mb) mb]
    [else (resolve-binding id ctx 'value)]))

(define (transformer-procedure t)
  (if (and (pair? t) (procedure? (cdr t))) (cdr t) t))

;; ---------------------------------------------------------------------------
;; expansion entry

(define (expand-generic s ctx [fuel 10000])
  (when (zero? fuel)
    (raise-syntax-error 'expand "macro expansion does not terminate" s))
  (define e (stx-e s))
  (cond
    [(symbol? e)
     ;; Macro application is an operator-position operation.  A macro name in
     ;; a binding or argument position is just an identifier; the language
     ;; consumer decides whether it is a valid reference.
     s]
    [(pair? e)
     (define head (car e))
     (cond
       [(and (identifier? head)
             (transformer-binding? (resolve-head-binding head ctx)))
        (expand-generic
         (apply-transformer
          (binding-payload (resolve-head-binding head ctx)) s ctx)
         ctx (sub1 fuel))]
       [(and (identifier? head)
             (core-form-binding? (resolve-head-binding head ctx)))
        (expand-generic-core
         (binding-payload (resolve-head-binding head ctx)) s ctx)]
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
                   (expand-generic-tail (cdr e) ctx))
             (stx-scopes s) (stx-srcloc s) (stx-props s))]
       [else (expand-generic s ctx)])]))

(define (expand-generic-tail s ctx)
  (cond
    [(syntax-end? s) s]
    [else
     (define e (stx-e s))
     (cond
       [(pair? e)
        (stx (cons (expand-generic (car e) ctx)
                   (expand-generic-tail (cdr e) ctx))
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
  (define intro (new-scope 'macro))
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

(define (local-expand s ctx)
  (let loop ([s s] [fuel 10000])
    (when (zero? fuel)
      (raise-syntax-error 'local-expand "macro expansion does not terminate" s))
    (define e (stx-e s))
    (define b
      (and (pair? e) (identifier? (car e))
           (resolve-head-binding (car e) ctx)))
    (if (transformer-binding? b)
        (loop (apply-transformer (binding-payload b) s ctx) (sub1 fuel))
        s)))

