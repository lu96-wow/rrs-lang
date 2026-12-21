#lang racket/base

;; rt language frontend (first vertical slice).
;;
;; Accepts macro-expanded macro-modules for language `rt` and parses a small,
;; strictly typed subset into printable s-exp AST:
;;
;;   (rt-program
;;     (entry <function-name>)
;;     (functions (<rt-function> ...)))
;;
;;   (rt-function (name <symbol>)
;;                (params ((<type> <symbol>) ...))
;;                (ret <type>)
;;                (body <rt-expr> ...))
;;
;; Subset covers: scalar parameters/results, integer literals, bool literals,
;; direct calls, + - * / rem, comparisons, boolean/bitwise ops, if, begin,
;; sequential let with typed bindings, set!, return.
;;
;; Unsupported forms fail with an explicit syntax error; the full backa-style
;; rt surface will be added incrementally behind the same AST contract.

(provide
 parse-rt-program
 parse-rt-module
 rt-program? rt-program-entry rt-program-functions
 rt-function? rt-function-name rt-function-params rt-function-ret
 rt-function-body
 rt-expr?
 rt-type-scalar?)

(require racket/list
         "../../common/api.rkt"
         "../../common/error.rkt"
         "../../macro/model.rkt")

;; ---------------------------------------------------------------------------
;; AST accessors

(define (tagged-list? x tag)
  (and (pair? x) (eq? (car x) tag)))

(define (tagged-field x key)
  (let loop ([xs (cdr x)])
    (cond
      [(null? xs) #f]
      [(and (pair? (car xs)) (eq? (caar xs) key)) (cadar xs)]
      [else (loop (cdr xs))])))

(define (rt-program? x) (tagged-list? x 'rt-program))
(define (rt-program-entry p) (tagged-field p 'entry))
(define (rt-program-functions p) (tagged-field p 'functions))

(define (rt-function? x) (tagged-list? x 'rt-function))
(define (rt-function-name f) (tagged-field f 'name))
(define (rt-function-params f) (tagged-field f 'params))
(define (rt-function-ret f) (tagged-field f 'ret))
(define (rt-function-body f) (tagged-field f 'body))

(define (rt-expr? x)
  (and (pair? x) (memq (car x) '(int bool var void prim call if begin let set! return)) #t))

(define (rt-type-scalar? t)
  (memq t '(s64 b64 bool void))) ; bool/void used in AST only

;; ---------------------------------------------------------------------------
;; errors / helpers

(define (parse-error who msg form)
  (raise-syntax-error who msg form))

(define (stx-elems who x)
  (define e (syntax-list-elements x))
  (unless e (parse-error who "expected proper syntax list" x))
  e)

(define (stx-datum x) (stx->datum x))

(define (parse-type who d form)
  (unless (symbol? d)
    (parse-error who (format "expected type symbol, got ~s" d) form))
  (case d
    [(s64 b64 bool void) d]
    [else (parse-error who (format "unsupported rt type in v0 subset: ~s" d) form)]))

(define (parse-param who stx)
  (define els (stx-elems who stx))
  (unless (= (length els) 2)
    (parse-error who "parameter must be (type name)" stx))
  (define ty (parse-type who (stx-datum (car els)) stx))
  (define name (stx-datum (cadr els)))
  (unless (symbol? name)
    (parse-error who "parameter name must be a symbol" stx))
  (list ty name))

(define (parse-formals who stx-elems)
  (for/list ([p (in-list stx-elems)])
    (parse-param who p)))

(define (parse-ret-type who stx)
  (parse-type who (stx-datum stx) stx))

;; ---------------------------------------------------------------------------
;; primitive signatures

(define primitive-arities
  '((+ . 2) (- . 2) (* . 2) (/ . 2) (rem . 2) (neg . 1)
    (= . 2) (!= . 2) (< . 2) (<= . 2) (> . 2) (>= . 2)
    (land . 2) (lor . 2) (lnot . 1)
    (band . 2) (bor . 2) (bxor . 2) (bnot . 1)
    (shl . 2) (shr . 2) (sar . 2)))

(define (primitive-arity name)
  (define hit (assq name primitive-arities))
  (and hit (cdr hit)))

;; ---------------------------------------------------------------------------
;; expression parser
;;
;; ctx = (cons local-env function-sigs)
;;   local-env      : hash symbol -> type
;;   function-sigs  : hash symbol -> (list param-types . ret-type)

(define (parse-expr who stx ctx)
  (define d (stx-datum stx))
  (define (expr x) (parse-expr who x ctx))
  (cond
    [(exact-integer? d)
     (list 'int d)]
    [(boolean? d)
     (list 'bool d)]
    [(symbol? d)
     (unless (hash-has-key? (car ctx) d)
       (parse-error who (format "unbound rt variable: ~a" d) stx))
     (list 'var d (hash-ref (car ctx) d))]
    [(and (pair? d) (symbol? (car d)))
     (define els (stx-elems who stx))
     (define head (car d))
     (case head
       [(return)
        (define args (cdr els))
        (cond
          [(null? args) (list 'return #f)]
          [(= (length args) 1) (list 'return (expr (car args)))]
          [else (parse-error who "malformed return" stx)])]
       [(begin)
        (define args (cdr els))
        (cond
          [(null? args) (list 'void)]
          [(null? (cdr args)) (expr (car args))]
          [else (list 'begin (for/list ([e (in-list args)]) (expr e)))])]
       [(if)
        (unless (= (length els) 4)
          (parse-error who "if requires test, then, else" stx))
        (list 'if (expr (cadr els)) (expr (caddr els)) (expr (cadddr els)))]
       [(let)
        (parse-let who stx ctx)]
       [(set!)
        (unless (= (length els) 3)
          (parse-error who "set! requires place and value" stx))
        (define place (stx-datum (cadr els)))
        (unless (symbol? place)
          (parse-error who "v0 set! only supports variable place" (cadr els)))
        (unless (hash-has-key? (car ctx) place)
          (parse-error who (format "set! of unbound variable: ~a" place) (cadr els)))
        (list 'set! place (expr (caddr els)) (hash-ref (car ctx) place))]
       [else
        (cond
          [(primitive-arity head)
           => (lambda (arity)
                (define args (cdr els))
                (unless (= (length args) arity)
                  (parse-error who (format "primitive ~a expects ~a args" head arity) stx))
                (list 'prim head (for/list ([e (in-list args)]) (expr e))))]
          [(hash-has-key? (cdr ctx) head)
           (define sig (hash-ref (cdr ctx) head))
           (define args (cdr els))
           (unless (= (length args) (length (car sig)))
             (parse-error who (format "function ~a expects ~a args" head (length (car sig))) stx))
           (list 'call head (for/list ([e (in-list args)]) (expr e)) (cdr sig))]
          [else
           (parse-error who (format "unbound rt function: ~a" head) stx)])])]
    [else
     (parse-error who (format "unsupported rt expression: ~s" d) stx)]))

(define (parse-let who stx ctx)
  (define els (stx-elems who stx))
  (unless (and (>= (length els) 2))
    (parse-error who "malformed let" stx))
  (define bindings-stx (cadr els))
  (define body-stx (cddr els))
  (define bindings (stx-elems who bindings-stx))
  (define env (hash-copy (car ctx)))
  (define parsed-bindings '())
  (for ([b (in-list bindings)])
    (define b-els (stx-elems who b))
    (unless (= (length b-els) 2)
      (parse-error who "let binding must be ((type name) init)" b))
    (define lhs-els (stx-elems who (car b-els)))
    (unless (= (length lhs-els) 2)
      (parse-error who "let binding must be ((type name) init)" b))
    (define ty (parse-type who (stx-datum (car lhs-els)) b))
    (define name-s (stx-datum (cadr lhs-els)))
    (unless (symbol? name-s)
      (parse-error who "let binding name must be a symbol" b))
    (define init (parse-expr who (cadr b-els) (cons env (cdr ctx))))
    (hash-set! env name-s ty)
    (set! parsed-bindings
          (append parsed-bindings (list (list name-s ty init)))))
  (define body-exprs
    (for/list ([e (in-list body-stx)])
      (parse-expr who e (cons env (cdr ctx)))))
  (unless (pair? body-exprs)
    (parse-error who "let body must be non-empty" stx))
  (list 'let parsed-bindings body-exprs))

;; ---------------------------------------------------------------------------
;; module parser

(define protocol-heads '(require provide replace layout-bind bind-rt-entry))

(define (parse-define who stx)
  (define els (stx-elems who stx))
  (unless (and (>= (length els) 4) (eq? (stx-datum (car els)) 'define))
    (parse-error who "expected (define (name (type arg) ...) ret body ...)" stx))
  (define head (cadr els))
  (define head-els (stx-elems who head))
  (unless (and (pair? head-els) (symbol? (stx-datum (car head-els))))
    (parse-error who "function define head must be (name formals ...)" head))
  (define name (stx-datum (car head-els)))
  (define formals (parse-formals who (cdr head-els)))
  (define ret (parse-ret-type who (caddr els)))
  (define body-stx (cdddr els))
  (unless (pair? body-stx)
    (parse-error who "function body must be non-empty" stx))
  (list 'raw-function name formals ret body-stx stx))

(define (parse-rt-module module)
  (define who 'rt-parse)
  (unless (macro-module? module)
    (error who "expected macro-module, got ~s" module))
  (unless (eq? (macro-module-lang module) 'rt)
    (parse-error who (format "expected rt module, got ~a" (macro-module-lang module))
                 (macro-module-source-form module)))
  (define forms (macro-module-syntax module))
  (define defs
    (for/list ([f (in-list forms)]
               #:unless (and (member (syntax-head-symbol f) protocol-heads) #t))
      (parse-define who f)))
  ;; first pass: signatures for all module functions
  (define sigs (make-hash))
  (for ([d (in-list defs)])
    (define name (list-ref d 1))
    (define params (list-ref d 2))
    (define ret (list-ref d 3))
    (when (hash-has-key? sigs name)
      (parse-error who (format "duplicate rt function: ~a" name) (list-ref d 5)))
    (hash-set! sigs name (cons (map car params) ret)))
  ;; second pass: parse bodies with module function table and initial params env
  (define functions
    (for/list ([d (in-list defs)])
      (define name (list-ref d 1))
      (define params (list-ref d 2))
      (define ret (list-ref d 3))
      (define body-stx (list-ref d 4))
      (define env (make-hash))
      (for ([p (in-list params)])
        (hash-set! env (cadr p) (car p)))
      (define body
        (for/list ([e (in-list body-stx)])
          (parse-expr who e (cons env sigs))))
      (list 'rt-function
            (list 'name name)
            (list 'params params)
            (list 'ret ret)
            (list 'body body))))
  (when (null? functions)
    (parse-error who "rt module must define at least one function" (macro-module-source-form module)))
  (define entry (rt-function-name (car functions)))
  (list 'rt-program
        (list 'entry entry)
        (list 'functions functions)))

(define (parse-rt-program modules entry-path)
  ;; modules: list of macro-modules (provider-first order from macro-program)
  (define rt-mods
    (filter (lambda (m) (eq? (macro-module-lang m) 'rt)) modules))
  (define user-rt
    (filter (lambda (m) (not (equal? (macro-module-path m) '#%rt-default-syntax))) rt-mods))
  (define entry-mod
    (cond
      [entry-path
       (or (for/first ([m (in-list rt-mods)]
                       #:when (equal? (macro-module-path m) entry-path))
             m)
           (error 'rt-parse "entry module not found: ~s" entry-path))]
      [(pair? user-rt) (car (reverse user-rt))]
      [else (error 'rt-parse "no rt module to compile")]))
  (parse-rt-module entry-mod))
