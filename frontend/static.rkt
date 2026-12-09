#lang racket/base

;; 01 §9.4: static variable expansion and pure-expression folding.
;;
;; StaticEnv maps a module-level name (symbol) to `'unknown` or a static
;; value.  Only module keys that are never `set!` may become static.

(provide (struct-out static)
         static-value?
         (struct-out static-env)
         make-static-env
         static-expand
         static-eval)

(require racket/list
         "syntax.rkt"
         "scope.rkt"
         "env.rkt"
         "parse.rkt"
         "prim.rkt")

(struct static (value) #:transparent)
(define (static-value? v) (static? v))

;; Reuse the phase-1 primitive table for pure host operations.  Only entries
;; in `pure-primitive?` are consulted.
(define pure-primitive-procedures (make-phase1-primitives))

;; ---------------------------------------------------------------------------
;; static evaluation

;; static-eval : core-expr × hash[symbol -> 'unknown | static] -> static | #f
(define (static-eval e env)
  (cond
    [(quote-expr? e) (static (quote-expr-datum e))]
    [(global-expr? e)
     (define v (hash-ref env (global-expr-sym e) 'unknown))
     (if (eq? v 'unknown) #f v)]
    [(if-expr? e)
     (define t (static-eval (if-expr-test e) env))
     (and t
          (static-eval (if (static-value t) (if-expr-then e) (if-expr-else e)) env))]
    [(begin-expr? e)
     (define vals (map (lambda (x) (static-eval x env)) (begin-expr-exprs e)))
     (and (pair? vals) (andmap static-value? vals) (car (reverse vals)))]
    [(prim-app-expr? e)
     (static-eval-primitive (prim-app-expr-prim e) (prim-app-expr-rands e) env)]
    [(prim-ref-expr? e) #f]
    [(app-expr? e) #f]
    [(box-expr? e) #f]
    [(box-ref-expr? e) #f]
    [(closure-expr? e) #f]
    [(var-ref-expr? e) #f]
    [(set-expr? e) #f]
    [(global-set-expr? e) #f]
    [(define-values-expr? e) #f]
    [(code-expr? e) #f]
    [else #f]))

(define (static-eval-primitive prim rands env)
  (and (pure-primitive? prim)
       (let ([vals (map (lambda (r) (static-eval r env)) rands)])
         (and (andmap static-value? vals)
              (let ([proc (hash-ref pure-primitive-procedures prim #f)])
                (and proc
                     (with-handlers ([exn:fail? (lambda (e) #f)])
                       (static (apply proc (map static-value vals))))))))))

;; ---------------------------------------------------------------------------
;; static environment

(struct static-env (bindings) #:transparent)

(define (make-static-env mod)
  (define global-syms (map global-entry-sym (module-expr-globals mod)))
  (define mutated-syms
    (append
     (for/list ([k (in-list (collect-mutated-keys mod))]
                #:when (module-key? k))
       (module-key-sym k))
     (collect-mutated-global-syms mod)))
  (define initial (for/hash ([s (in-list global-syms)]) (values s 'unknown)))
  (let loop ([env initial] [changed? #t])
    (if (not changed?)
        (static-env env)
        (let-values ([(env* any?)
                      (for/fold ([env env] [any? #f])
                                ([d (in-list (module-expr-body mod))])
                        (cond
                          [(define-values-expr? d)
                           (define key (define-values-expr-id d))
                           (if (not (module-key? key))
                               (values env any?)
                               (let ([sym (module-key-sym key)])
                                 (cond
                                   [(or (not (member sym global-syms))
                                        (member sym mutated-syms))
                                    (values env any?)]
                                   [(eq? (hash-ref env sym 'unknown) 'unknown)
                                    (define v (static-eval (define-values-expr-rhs d) env))
                                    (if v
                                        (values (hash-set env sym v) #t)
                                        (values env any?))]
                                   [else (values env any?)])))]
                          [else (values env any?)]))])
          (loop env* any?)))))

;; ---------------------------------------------------------------------------
;; transform

(define (static-expand mod env*)
  (define env (static-env-bindings env*))
  (define (fold-expression e)
    (cond
      [(global-expr? e)
       (define v (hash-ref env (global-expr-sym e) 'unknown))
       (if (static? v) (quote-expr (static-value v)) e)]
      [(define-values-expr? e)
       (define key (define-values-expr-id e))
       (cond
         [(module-key? key)
          (define v (hash-ref env (module-key-sym key) 'unknown))
          (if (static? v)
              (define-values-expr key (quote-expr (static-value v)))
              (define-values-expr key (fold-expression (define-values-expr-rhs e))))]
         [else e])]
      [(if-expr? e)
       (define test (fold-expression (if-expr-test e)))
       (define s (static-eval test env))
       (cond
         [(static? s)
          (if (static-value s) (fold-expression (if-expr-then e)) (fold-expression (if-expr-else e)))]
         [else (if-expr test (fold-expression (if-expr-then e)) (fold-expression (if-expr-else e)))])]
      [(begin-expr? e)
       (define es (map fold-expression (begin-expr-exprs e)))
       (define vals (map (lambda (x) (static-eval x env)) es))
       (if (and (pair? vals) (andmap static? vals))
           (quote-expr (static-value (car (reverse vals))))
           (begin-expr es))]
      [(prim-app-expr? e)
       (define rands (map fold-expression (prim-app-expr-rands e)))
       (define e* (prim-app-expr (prim-app-expr-prim e) rands))
       (define s (static-eval e* env))
       (if s (quote-expr (static-value s)) e*)]
      [(prim-ref-expr? e) e]
      [(app-expr? e)
       (app-expr (fold-expression (app-expr-rator e)) (map fold-expression (app-expr-rands e)))]
      [(code-expr? e) (struct-copy code-expr e [body (map fold-expression (code-expr-body e))])]
      [(closure-expr? e) (struct-copy closure-expr e [code (fold-expression (closure-expr-code e))])]
      [(set-expr? e) (struct-copy set-expr e [rhs (fold-expression (set-expr-rhs e))])]
      [(box-expr? e) (struct-copy box-expr e [rhs (fold-expression (box-expr-rhs e))])]
      [(global-set-expr? e) (struct-copy global-set-expr e [rhs (fold-expression (global-set-expr-rhs e))])]
      [else e]))
  (struct-copy module-expr mod [body (map fold-expression (module-expr-body mod))]))
