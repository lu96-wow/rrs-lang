#lang racket/base

;; 01 §9: expanded syntax -> core-expr (no scopes; only keys).
;;
;; `parse` never expands and never mutates scopes (S7).  `quote-syntax`,
;; `#%define-syntaxes`, and `begin-for-syntax` are consumed by the expander
;; and do not produce core-expr.

(provide
 (struct-out module-expr)
 (struct-out global-entry)
 (struct-out define-values-expr)
 (struct-out code-expr)
 (struct-out free-entry)
 (struct-out core-facts)
 (struct-out app-expr)
 (struct-out if-expr)
 (struct-out begin-expr)
 (struct-out set-expr)
 (struct-out box-expr)
 (struct-out box-ref-expr)
 (struct-out closure-expr)
 (struct-out global-expr)
 (struct-out global-set-expr)
 (struct-out prim-app-expr)
 (struct-out prim-ref-expr)
 (struct-out quote-expr)
 (struct-out var-ref-expr)
 parse-module
 parse-expression
 module-key?
 module-key-sym
 collect-core-facts
 collect-mutated-global-syms
 collect-mutated-keys
 collect-captured-keys
 collect-boxed-keys)

(require racket/list
         racket/match
         "../common/api.rkt"
         "../syntax/api.rkt")

(struct module-expr (path globals body) #:transparent)
(struct global-entry (sym key) #:transparent)
(struct define-values-expr (id rhs) #:transparent) ; id = key
(struct code-expr (name formals free layout body) #:transparent)
(struct free-entry (key mode) #:transparent)
(struct app-expr (rator rands) #:transparent)
(struct if-expr (test then else) #:transparent)
(struct begin-expr (exprs) #:transparent)
(struct set-expr (key rhs) #:transparent)
(struct box-expr (rhs) #:transparent)
(struct box-ref-expr (key) #:transparent)
(struct closure-expr (code free-refs) #:transparent)
(struct global-expr (sym) #:transparent)
(struct global-set-expr (sym rhs) #:transparent)
(struct prim-app-expr (prim rands) #:transparent)
;; Internal extension: R5 says primitives are first-class, while 01 §9.2
;; lists no prim-ref node.  Keeping the primitive id here preserves the
;; frozen shape of every other core-expr variant.
(struct prim-ref-expr (prim) #:transparent)
(struct quote-expr (datum) #:transparent)
(struct var-ref-expr (key) #:transparent)

(define code-counter 0)
(define (next-code-name)
  (begin0 (string->symbol (format "code~a" code-counter))
          (set! code-counter (add1 code-counter))))

;; ---------------------------------------------------------------------------
;; key classification

(define (module-key? k) (module-symbol? k))
(define (module-key-sym k) (module-symbol-name k))

(define (resolve-syntax-binding id ctx [space 'value])
  (resolve id 0 space (initial-lookup (ectx-env ctx))))

(define (core-form-tag id ctx)
  (define b (resolve-syntax-binding id ctx 'value))
  (and (binding? b) (eq? (binding-kind b) 'core-form) (binding-payload b)))

(define (parse-module syn)
  (define els (stx->list syn))
  (unless (and els (>= (length els) 4))
    (raise-syntax-error 'parse "expected a module" syn))
  (match-define (list _ path lang body ...) els)
  (define path* (stx-e path))
  (define msc (new-scope 'parse-module)) ; never added; only for context shape
  (define ctx (make-ectx (make-initial-env) #:context 'module
                         #:module (module-ctx path* msc (stx-e lang))))
  (define globals '())
  (define out-body '())
  (for ([f (in-list body)])
    (define e (stx-e f))
    (define tag (and (pair? e) (identifier? (car e))
                     (core-form-tag (car e) ctx)))
    (case tag
      [(#%define-values)
       (define ids (syntax-list-elements (cadr (stx->list f))))
       (unless (and ids (= (length ids) 1))
         (raise-syntax-error 'parse "v1 only supports one defined identifier" f))
       (define id (car ids))
       (define key (binding-payload (resolve-syntax-binding id ctx)))
       (unless (module-key? key)
         (raise-syntax-error 'parse "module definition did not resolve to a global key" id))
       (set! globals (cons (global-entry (module-key-sym key) key) globals))
       (define rhs (parse-expression (caddr (stx->list f)) ctx))
       (set! out-body (cons (define-values-expr key rhs) out-body))]
      [(#%define-syntaxes begin-for-syntax) (void)]
      [else
       (set! out-body (cons (parse-expression f ctx) out-body))]))
  (define mod (module-expr path* (reverse globals) (reverse out-body)))
  (annotate-boxing mod))

;; ---------------------------------------------------------------------------
;; expressions

(define (parse-expression s ctx)
  (define e (stx-e s))
  (cond
    [(symbol? e)
     (parse-identifier s ctx)]
    [(and (pair? e) (identifier? (car e)))
     (define tag (core-form-tag (car e) ctx))
     (case tag
       [(#%app) (parse-application s ctx)]
       [(#%datum)
        (define d (stx->datum (cdr e)))
        (quote-expr d)]
       [(#%top)
        (raise-syntax-error 'parse "unbound identifier reached parse" s)]
       [(quote) (quote-expr (stx->datum (cadr (stx->list s))))]
       [(quote-syntax)
        (raise-syntax-error 'parse "quote-syntax cannot appear at phase 0" s)]
       [(if)
        (define els (stx->list s))
        (if-expr (parse-expression (cadr els) ctx)
                 (parse-expression (caddr els) ctx)
                 (if (= (length els) 4) (parse-expression (cadddr els) ctx)
                     (quote-expr #f)))]
       [(begin)
        (define els (stx->list s))
        (begin-expr (for/list ([x (in-list (cdr els))]) (parse-expression x ctx)))]
       [(lambda) (parse-lambda s ctx)]
       [(set!) (parse-assignment s ctx)]
       [else (raise-syntax-error 'parse (format "unexpected core form: ~a" tag) s)])]
    [else (raise-syntax-error 'parse "unexpected syntax" s)]))

(define (parse-identifier s ctx)
  (define b (resolve-syntax-binding s ctx))
  (cond
    [(eq? b 'ambiguous) (raise-syntax-error 'parse "ambiguous identifier" s)]
    [(not b) (raise-syntax-error 'parse "unbound identifier" s)]
    [(eq? (binding-kind b) 'variable)
     (define key (binding-payload b))
     (if (module-key? key)
         (global-expr key)
         (var-ref-expr key))]
    [(eq? (binding-kind b) 'primitive)
     (prim-ref-expr (binding-payload b))]
    [else (raise-syntax-error 'parse "macro/core form reached parse" s)]))

(define (parse-application s ctx)
  (define els (stx->list s))
  (unless (and els (pair? (cdr els)))
    (raise-syntax-error 'parse "malformed application" s))
  (define rator (cadr els))
  (define rands (cddr els))
  (define rb (and (identifier? rator) (resolve-syntax-binding rator ctx 'value)))
  (if (and (binding? rb) (eq? (binding-kind rb) 'primitive))
      (prim-app-expr (binding-payload rb)
                     (for/list ([r (in-list rands)]) (parse-expression r ctx)))
      (app-expr (parse-expression rator ctx)
                (for/list ([r (in-list rands)]) (parse-expression r ctx)))))

(define (parse-lambda s ctx)
  (define els (stx->list s))
  (define formal-ids (stx->list (cadr els)))
  (unless (and formal-ids (andmap identifier? formal-ids))
    (raise-syntax-error 'parse "malformed lambda formals" s))
  (define formals
    (for/list ([id (in-list formal-ids)])
      (define b (resolve-syntax-binding id ctx 'value))
      (unless (and (binding? b) (eq? (binding-kind b) 'variable))
        (raise-syntax-error 'parse "lambda formal did not resolve to a local variable" id))
      (binding-payload b)))
  (define body (for/list ([x (in-list (cddr els))]) (parse-expression x ctx)))
  (define free-keys (collect-free-keys-from body formals))
  (define free (for/list ([k (in-list free-keys)]) (free-entry k 'value)))
  (closure-expr (code-expr (next-code-name) formals free #f body) free))

(define (parse-assignment s ctx)
  (define els (stx->list s))
  (define id (cadr els))
  (define b (resolve-syntax-binding id ctx))
  (unless (and (binding? b) (eq? (binding-kind b) 'variable))
    (raise-syntax-error 'parse "set! target is not a variable" id))
  (define key (binding-payload b))
  (define rhs (parse-expression (caddr els) ctx))
  (if (module-key? key)
      (global-set-expr key rhs)
      (set-expr key rhs)))

;; ---------------------------------------------------------------------------
;; free variables

(define (key-in? k ks) (and (member k ks) #t))

(define (collect-free-keys-from exprs bound)
  (remove-duplicates
   (append* (for/list ([e (in-list exprs)]) (collect-free-keys e bound)))))

(define (collect-free-keys e bound)
  (cond
    [(var-ref-expr? e)
     (if (key-in? (var-ref-expr-key e) bound) '()
         (list (var-ref-expr-key e)))]
    [(box-ref-expr? e)
     (if (key-in? (box-ref-expr-key e) bound) '()
         (list (box-ref-expr-key e)))]
    [(set-expr? e)
     (append (if (key-in? (set-expr-key e) bound) '()
                 (list (set-expr-key e)))
             (collect-free-keys (set-expr-rhs e) bound))]
    [(box-expr? e) (collect-free-keys (box-expr-rhs e) bound)]
    [(app-expr? e)
     (collect-free-keys-from (cons (app-expr-rator e) (app-expr-rands e)) bound)]
    [(if-expr? e)
     (collect-free-keys-from (list (if-expr-test e) (if-expr-then e) (if-expr-else e))
                         bound)]
    [(begin-expr? e) (collect-free-keys-from (begin-expr-exprs e) bound)]
    [(closure-expr? e)
     ;; The child code's free list already accounts for its own formals.
     (filter (lambda (k) (not (key-in? k bound)))
             (map free-entry-key (closure-expr-free-refs e)))]
    [(code-expr? e)
     (collect-free-keys-from (code-expr-body e)
                             (append (code-expr-formals e) bound))]
    [(global-expr? e) '()]
    [(global-set-expr? e) (collect-free-keys (global-set-expr-rhs e) bound)]
    [(prim-app-expr? e) (collect-free-keys-from (prim-app-expr-rands e) bound)]
    [(prim-ref-expr? e) '()]
    [(define-values-expr? e) (collect-free-keys (define-values-expr-rhs e) bound)]
    [else '()]))

;; ---------------------------------------------------------------------------
;; boxed? = captured? ∧ mutated?  (02 §2.3)

;; Generic child relation used by the read-only analyses below.  Keeping this
;; in one place means a new core-expr variant only has to be added once.
(define (core-expr-children e)
  (cond
    [(define-values-expr? e) (list (define-values-expr-rhs e))]
    [(code-expr? e) (code-expr-body e)]
    [(app-expr? e) (cons (app-expr-rator e) (app-expr-rands e))]
    [(if-expr? e) (list (if-expr-test e) (if-expr-then e) (if-expr-else e))]
    [(begin-expr? e) (begin-expr-exprs e)]
    [(set-expr? e) (list (set-expr-rhs e))]
    [(box-expr? e) (list (box-expr-rhs e))]
    [(closure-expr? e) (list (closure-expr-code e))]
    [(global-set-expr? e) (list (global-set-expr-rhs e))]
    [(prim-app-expr? e) (prim-app-expr-rands e)]
    [(module-expr? e) (module-expr-body e)]
    [else '()]))

;; Module-wide facts in one traversal.  Free keys are lexical (per code body),
;; so they stay in `collect-free-keys`; these fields are context-free facts that
;; static expansion and boxing need.
(struct core-facts (captured mutated mutated-globals boxed) #:transparent)

(define (collect-core-facts e)
  (define captured-rev '())
  (define mutated '())
  (define mutated-globals '())
  (let walk ([x e])
    (when (code-expr? x)
      (set! captured-rev
            (append (reverse (map free-entry-key (code-expr-free x))) captured-rev)))
    (when (set-expr? x)
      (set! mutated (cons (set-expr-key x) mutated)))
    (when (global-set-expr? x)
      (set! mutated-globals (cons (global-set-expr-sym x) mutated-globals)))
    (for-each walk (core-expr-children x)))
  (define captured (remove-duplicates (reverse captured-rev)))
  (define mutated* (remove-duplicates mutated))
  (define mutated-set (set->hash mutated*))
  (core-facts captured mutated* (remove-duplicates mutated-globals)
              (filter (lambda (k) (hash-has-key? mutated-set k)) captured)))

(define (collect-captured-keys e) (core-facts-captured (collect-core-facts e)))
(define (collect-mutated-keys e) (core-facts-mutated (collect-core-facts e)))
(define (collect-mutated-global-syms e) (core-facts-mutated-globals (collect-core-facts e)))
(define (collect-boxed-keys e) (core-facts-boxed (collect-core-facts e)))
;; Generic child rewriting.  New core-expr variants go here once; analyses that
;; only need child traversal keep using `core-expr-children`.
(define (map-core-expr e f)
  (cond
    [(define-values-expr? e)
     (struct-copy define-values-expr e [rhs (f (define-values-expr-rhs e))])]
    [(code-expr? e)
     (struct-copy code-expr e [body (map f (code-expr-body e))])]
    [(app-expr? e)
     (struct-copy app-expr e
                  [rator (f (app-expr-rator e))]
                  [rands (map f (app-expr-rands e))])]
    [(if-expr? e)
     (struct-copy if-expr e
                  [test (f (if-expr-test e))]
                  [then (f (if-expr-then e))]
                  [else (f (if-expr-else e))])]
    [(begin-expr? e)
     (struct-copy begin-expr e [exprs (map f (begin-expr-exprs e))])]
    [(set-expr? e)
     (struct-copy set-expr e [rhs (f (set-expr-rhs e))])]
    [(box-expr? e)
     (struct-copy box-expr e [rhs (f (box-expr-rhs e))])]
    [(closure-expr? e)
     (struct-copy closure-expr e [code (f (closure-expr-code e))])]
    [(global-set-expr? e)
     (struct-copy global-set-expr e [rhs (f (global-set-expr-rhs e))])]
    [(prim-app-expr? e)
     (struct-copy prim-app-expr e [rands (map f (prim-app-expr-rands e))])]
    [(module-expr? e)
     (struct-copy module-expr e [body (map f (module-expr-body e))])]
    [else e]))

;; Set free-entry modes and expose the fact to later passes.  Insertion of
;; explicit box-expr/box-ref-expr nodes belongs to the memory-axis pass; parse
;; only commits the mode (02 §4.4: lower must not choose it).
(define (annotate-boxing mod)
  (define facts (collect-core-facts mod))
  (define boxed (core-facts-boxed facts))
  (define (rewrite e)
    (cond
      ;; code/closure 需要额外改 free 的 mode；其余节点统一走 map-core-expr。
      [(code-expr? e)
       (struct-copy code-expr e
                    [free (for/list ([f (in-list (code-expr-free e))])
                            (free-entry (free-entry-key f)
                                        (if (key-in? (free-entry-key f) boxed)
                                            'box 'value)))]
                    [body (map rewrite (code-expr-body e))])]
      [(closure-expr? e)
       (struct-copy closure-expr e
                    [code (rewrite (closure-expr-code e))]
                    [free-refs
                     (for/list ([f (in-list (closure-expr-free-refs e))])
                       (free-entry (free-entry-key f)
                                   (if (key-in? (free-entry-key f) boxed)
                                       'box 'value)))])]
      [else (map-core-expr e rewrite)]))
  (rewrite mod))
