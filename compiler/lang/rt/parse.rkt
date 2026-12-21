#lang racket/base

;; rt parser: macro-module syntax -> typed struct AST (type checking is a
;; separate pass in check.rkt).

(provide parse-rt-module/raw parse-rt-program/raw
         primitive-arity primitive-arities)

(require racket/list
         racket/vector
         "../../common/api.rkt"
         "../../macro/model.rkt"
         "ast.rkt")

;; ---------------------------------------------------------------------------
;; parsing helpers

(struct raw-function-def (name formals ret body-stx source-stx) #:transparent)

(define (parse-error who msg form)
  (raise-syntax-error who msg form))

(define (stx-elems who x)
  (define e (syntax-list-elements x))
  (unless e (parse-error who "expected proper syntax list" x))
  e)

(define (parse-type who id form)
  (unless (identifier? id)
    (parse-error who (format "expected type symbol, got ~s" (stx->datum id)) form))
  (define d (stx-e id))
  (case d
    [(s64 b64 bool void) d]
    [else (parse-error who (format "unsupported rt type: ~s" d) form)]))

(define (parse-param who stx)
  (define els (stx-elems who stx))
  (unless (= (length els) 2)
    (parse-error who "parameter must be (type name)" stx))
  (define ty (parse-type who (car els) stx))
  (define name-id (cadr els))
  (unless (identifier? name-id)
    (parse-error who "parameter name must be a symbol" stx))
  (define name (stx-e name-id))
  (rt-param ty name))

(define primitive-arities
  '((+ . 2) (- . 2) (* . 2) (/ . 2) (rem . 2) (neg . 1)
    (= . 2) (!= . 2) (< . 2) (<= . 2) (> . 2) (>= . 2)
    (land . 2) (lor . 2) (lnot . 1)
    (band . 2) (bor . 2) (bxor . 2) (bnot . 1)
    (shl . 2) (shr . 2) (sar . 2)))

(define (primitive-arity name)
  (define hit (assq name primitive-arities))
  (and hit (cdr hit)))

;; ctx = (cons local-env function-sigs)
(define (parse-expr who stx ctx)
  (define (expr x) (parse-expr who x ctx))
  (cond
    [(exact-integer? (stx-e stx)) (rt-int (stx-e stx))]
    [(boolean? (stx-e stx)) (rt-bool (stx-e stx))]
    [(identifier? stx)
     (define name (stx-e stx))
     (define ty (hash-ref (car ctx) name #f))
     (unless ty
       (parse-error who (format "unbound rt variable: ~a" name) stx))
     (rt-var name ty)]
    [(and (syntax-pair? stx) (identifier? (syntax-car stx)))
     (define els (stx-elems who stx))
     (define head (stx-e (car els)))
     (case head
       [(return)
        (define args (cdr els))
        (cond
          [(null? args) (rt-return #f)]
          [(= (length args) 1) (rt-return (expr (car args)))]
          [else (parse-error who "malformed return" stx)])]
       [(begin)
        (define args (cdr els))
        (cond
          [(null? args) (rt-void)]
          [(null? (cdr args)) (expr (car args))]
          [else
           (rt-begin
            (list->vector (for/list ([e (in-list args)]) (expr e))))])]
       [(if)
        (unless (= (length els) 4)
          (parse-error who "if requires test, then, else" stx))
        (rt-if (expr (cadr els)) (expr (caddr els)) (expr (cadddr els)))]
       [(let) (parse-let who stx ctx)]
       [(set!)
        (unless (= (length els) 3)
          (parse-error who "set! requires place and value" stx))
        (define place-id (cadr els))
        (unless (identifier? place-id)
          (parse-error who "set! only supports variable place" place-id))
        (define place (stx-e place-id))
        (define ty (hash-ref (car ctx) place #f))
        (unless ty
          (parse-error who (format "set! of unbound variable: ~a" place) place-id))
        (rt-set! place (expr (caddr els)) ty)]
       [else
        (cond
          [(primitive-arity head)
           => (lambda (arity)
                (define args (cdr els))
                (unless (= (length args) arity)
                  (parse-error who (format "primitive ~a expects ~a args" head arity) stx))
                (rt-prim head
                         (list->vector
                          (for/list ([e (in-list args)]) (expr e)))))]
          [(hash-has-key? (cdr ctx) head)
           (define sig (hash-ref (cdr ctx) head))
           (define args (cdr els))
           (unless (= (length args) (length (car sig)))
             (parse-error who
                          (format "function ~a expects ~a args"
                                  head (length (car sig))) stx))
           (rt-call head
                    (list->vector (for/list ([e (in-list args)]) (expr e)))
                    (cdr sig))]
          [else
           (parse-error who (format "unbound rt function: ~a" head) stx)])])]
    [else
     (parse-error who (format "unsupported rt expression: ~s" (stx->datum stx)) stx)]))

(define (parse-let who stx ctx)
  (define els (stx-elems who stx))
  (unless (>= (length els) 2)
    (parse-error who "malformed let" stx))
  (define bindings-stx (cadr els))
  (define body-stx (cddr els))
  (define bindings (stx-elems who bindings-stx))
  (define env (hash-copy (car ctx)))
  (define parsed-rev '())
  (for ([b (in-list bindings)])
    (define b-els (stx-elems who b))
    (unless (= (length b-els) 2)
      (parse-error who "let binding must be ((type name) init)" b))
    (define lhs-els (stx-elems who (car b-els)))
    (unless (= (length lhs-els) 2)
      (parse-error who "let binding must be ((type name) init)" b))
    (define ty (parse-type who (car lhs-els) b))
    (define name-id (cadr lhs-els))
    (unless (identifier? name-id)
      (parse-error who "let binding name must be a symbol" b))
    (define name-s (stx-e name-id))
    (define init (parse-expr who (cadr b-els) (cons env (cdr ctx))))
    (hash-set! env name-s ty)
    (set! parsed-rev (cons (rt-let-binding name-s ty init) parsed-rev)))
  (define body-exprs
    (for/list ([e (in-list body-stx)])
      (parse-expr who e (cons env (cdr ctx)))))
  (unless (pair? body-exprs)
    (parse-error who "let body must be non-empty" stx))
  (rt-let (list->vector (reverse parsed-rev))
          (list->vector body-exprs)))

;; ---------------------------------------------------------------------------
;; module parser

(define (parse-define who stx)
  (define els (stx-elems who stx))
  (unless (and (>= (length els) 4)
               (identifier? (car els))
               (eq? (stx-e (car els)) 'define))
    (parse-error who "expected (define (name (type arg) ...) ret body ...)" stx))
  (define head (cadr els))
  (define head-els (stx-elems who head))
  (unless (and (pair? head-els) (identifier? (car head-els)))
    (parse-error who "function define head must be (name formals ...)" head))
  (define name (stx-e (car head-els)))
  (define formals (for/list ([p (in-list (cdr head-els))]) (parse-param who p)))
  (define ret (parse-type who (caddr els) (caddr els)))
  (define body-stx (cdddr els))
  (unless (pair? body-stx)
    (parse-error who "function body must be non-empty" stx))
  (raw-function-def name (list->vector formals) ret body-stx stx))

(define (parse-rt-module/raw module)
  (define who 'rt-parse)
  (unless (macro-module? module)
    (error who "expected macro-module, got ~s" module))
  (unless (eq? (macro-module-lang module) 'rt)
    (parse-error who (format "expected rt module, got ~a" (macro-module-lang module))
                 (macro-module-source-form module)))
  (define forms (vector->list (macro-module-syntax module)))
  (define (protocol-head? f)
    (define h (syntax-head-symbol f))
    (and (memq h protocol-form-heads) #t))
  (for ([f (in-list forms)])
    (define h (syntax-head-symbol f))
    (when (memq h '(layout-bind bind-rt-entry))
      (parse-error who (format "unsupported rt protocol form: ~a" h) f)))
  (define defs
    (for/list ([f (in-list forms)] #:unless (protocol-head? f))
      (parse-define who f)))
  (define sigs (make-hash))
  (for ([d (in-list defs)])
    (define name (raw-function-def-name d))
    (when (hash-has-key? sigs name)
      (parse-error who (format "duplicate rt function: ~a" name)
                   (raw-function-def-source-stx d)))
    (hash-set! sigs name
               (cons (map rt-param-type (vector->list (raw-function-def-formals d)))
                     (raw-function-def-ret d))))
  (define functions
    (for/list ([d (in-list defs)])
      (define name (raw-function-def-name d))
      (define params (raw-function-def-formals d))
      (define ret (raw-function-def-ret d))
      (define env (make-hash))
      (for ([p (in-vector params)])
        (hash-set! env (rt-param-name p) (rt-param-type p)))
      (define body
        (for/list ([e (in-list (raw-function-def-body-stx d))])
          (parse-expr who e (cons env sigs))))
      (rt-function name params ret (list->vector body))))
  (when (null? functions)
    (parse-error who "rt module must define at least one function"
                 (macro-module-source-form module)))
  (rt-program (rt-function-name (car functions)) (list->vector functions)))

(define (parse-rt-program/raw modules entry-path)
  (define rt-mods
    (filter (lambda (m) (eq? (macro-module-lang m) 'rt)) modules))
  (define default-path (datum->module-path '#%rt-default-syntax))
  (define user-rt
    (filter (lambda (m)
              (not (module-path=? (macro-module-path m) default-path)))
            rt-mods))
  (define entry-mod
    (cond
      [entry-path
       (define ep (datum->module-path entry-path))
       (or (for/first ([m (in-list rt-mods)]
                       #:when (module-path=? (macro-module-path m) ep))
             m)
           (error 'rt-parse "entry module not found: ~s"
                  (module-path->datum ep)))]
      [(pair? user-rt) (car (reverse user-rt))]
      [else (error 'rt-parse "no rt module to compile")]))
  (parse-rt-module/raw entry-mod))
