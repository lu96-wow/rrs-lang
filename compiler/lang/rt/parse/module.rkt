#lang racket/base

;; rt module and function-body parsing.

(provide parse-rt-module)

(require racket/list
         racket/match
         "../../../common/api.rkt"
         "../../../macro/model.rkt"
         "../datum.rkt"
         "../names.rkt"
         "../declare/forms.rkt"
         "../errors.rkt"
         "context.rkt"
         "expr.rkt")

;; ---------------------------------------------------------------------------
;; module entry

(define (parse-rt-module macro-module decls
                        #:scope-world [scope-world (make-scope-world)])
  (with-rt-diagnostics
   (lambda ()
     (define path (macro-module-path macro-module))
     (define module-scope (macro-module-scope macro-module))
     (define forms (effective-module-forms (macro-module-syntax macro-module)))
     (define c (build-pctx decls path module-scope scope-world))
     (define funs-rev '())
     (define globals-rev '())
     (define consts-rev '())
     (for ([f (in-list forms)])
       (define head (syntax-head-symbol f))
       (define src (src-of f))
       (cond
         [(memq head '(struct layout-struct require provide replace layout-bind bind-rt-entry boundary-export))
          (void)]
         [(form-function-header f)
          => (lambda (h)
               (set! funs-rev (cons (parse-function-form c f h) funs-rev)))]
         [(form-variable-decl f)
          => (lambda (v)
               (set! globals-rev
                     (cons (parse-module-variable c f v) globals-rev)))]
         [(form-const-decl f)
          => (lambda (cd)
               (set! consts-rev
                     (cons (parse-const-decl c f cd) consts-rev)))]
         [(eq? head 'define-const)
          (rt-fail 'rt-parse
                   "define-const expects (define-const ((type) name) init)"
                   (stx->datum f) src)]
         [else
          (rt-fail 'rt-parse
                   (format "unsupported module-level form: ~a" (stx->datum f))
                   (stx->datum f) src)]))
     (values
      (make-rt-module path
                      (reverse globals-rev)
                      (reverse funs-rev)
                      (reverse consts-rev))
      '()))))

(define (parse-const-decl c form cd)
  (match-define (list 'const name-id _type-syn init-syn) cd)
  (define-values (key type) (resolve-value name-id c))
  (define init (parse-expr c init-syn (src-of form)))
  (make-rt-const key (stx-e name-id) type init))

(define (parse-module-variable c form v)
  (match-define (list 'var name-id type-syn init-syn) v)
  (define-values (key type) (resolve-value name-id c))
  (define gd (hash-ref (pctx-global-by-key c) key #f))
  (unless gd
    (rt-fail 'rt-parse (format "missing global declaration: ~a" (stx->datum name-id))
             (stx->datum name-id) (src-of form)))
  (define init
    (and init-syn (parse-expr c init-syn (src-of form))))
  (make-rt-global key (global-decl-label gd) type init))

(define (parse-function-form c form h)
  (match-define (list 'header name-id formals ret body-syn) h)
  (define-values (key label fd) (resolve-function name-id c))
  (define sc (new-scope (pctx-world c) 'local))
  ;; Pair each formal with its declared signature entry by position.
  (define decl-formal-types (fun-decl-param-types fd))
  (define hidden-formals
    ;; Boundary-exported functions omit the hidden trailing raw boundary-state
    ;; formal in source; synthesize it and bind `bstate` so may-gc boundary
    ;; bodies can refer to it.  Internal calls to other boundary-exported
    ;; functions can forward the caller's bstate.
    (for/list ([type (in-list (drop decl-formal-types (length formals)))]
               [i (in-naturals)])
      (define sym (if (zero? i) 'bstate
                      (string->symbol (format "bstate~a" i))))
      (define id0 (datum->syntax form sym))
      (define id (add-scope-to-syntax id0 sc))
      (define key* (install-local-binding! c id type (src-of form)))
      (make-typed-formal key* type sym)))
  (define typed-formals
    (append
     (for/list ([fm (in-list formals)] [i (in-naturals)])
       (match (syntax-list-elements fm)
         [(list t v)
          (define fm* (add-scope-to-syntax fm sc))
          (define v* (cadr (syntax-list-elements fm*)))
          (define type (if (< i (length decl-formal-types))
                           (list-ref decl-formal-types i)
                           (parse-type-in c t)))
          (define key* (install-local-binding! c v* type (src-of fm)))
          (make-typed-formal key* type (stx-e v*))]
         [_ (rt-fail 'rt-parse "bad formal" (stx->datum fm) (src-of fm))]))
     hidden-formals))
  (define body*
    (for/list ([b (in-list body-syn)])
      (add-scope-to-syntax b sc)))
  (define old-bstate-key (pctx-bstate-key c))
  (define hidden-bstate-key
    (and (pair? hidden-formals)
         (typed-formal-key (car hidden-formals))))
  (set-pctx-bstate-key! c hidden-bstate-key)
  (define body-ast
    (dynamic-wind
      void
      (lambda ()
        (parse-block c body* (lambda () (src-of form)) (src-of form)))
      (lambda () (set-pctx-bstate-key! c old-bstate-key))))
  (make-typed-fun label (stx-e name-id) typed-formals (fun-decl-ret fd)
                  body-ast (src-of form)))
