#lang racket/base

;; Syntax-phase macro language: expansion and evaluation.

(provide expand-phase
         evaluate-phase)

(require racket/list
         racket/match
         "../common/api.rkt"
         "../common/error.rkt"
         "expand-basic.rkt"
         "context.rkt"
         "phase-env.rkt"
         "phase-eval.rkt"
         "phase-prims.rkt"
         "initial-env.rkt"
         "syntax-plan.rkt")

;; ---------------------------------------------------------------------------
;; phase expansion

(define (evaluate-phase stx ctx)
  (define frame (or (ectx-phase-env ctx) (make-phase-frame)))
  (eval-for-syntax stx ctx frame (make-phase-primitives)))

(define (expand-phase s ctx [fuel 10000])
  (when (zero? fuel)
    (raise-syntax-error 'expand "phase macro expansion does not terminate" s))
  (define e (stx-e s))
  (cond
    [(symbol? e) (expand-phase-identifier s ctx fuel)]
    [(and (pair? e) (identifier? (car e))) (expand-phase-form s ctx fuel)]
    [(or (pair? e) (null? e)) (expand-phase-implicit '#%app s ctx)]
    [else (expand-phase-implicit '#%datum s ctx)]))

(define (expand-phase-identifier s ctx [fuel 10000])
  (define b (resolve-binding s ctx 'value))
  (cond
    [(eq? b 'ambiguous) (raise-syntax-error 'expand "ambiguous identifier" s)]
    [(not b)
     (if (eq? (ectx-context ctx) 'module)
         (raise-syntax-error 'expand
                             (format "unbound identifier in module: ~a" (stx-e s))
                             s)
         (expand-phase-implicit '#%top s ctx))]
    [(core-form-binding? b)
     (raise-syntax-error 'expand "core form used as an identifier" s)]
    [else s]))

(define (expand-phase-form s ctx [fuel 10000])
  (define e (stx-e s))
  (define head (car e))
  (define stops (current-local-stop-ids))
  (define (stop? id)
    (and stops
         (for/or ([sid (in-list stops)])
           (and (identifier? sid)
                (free-identifier=? (ectx-world ctx) id sid (ectx-phase ctx) 'all
                                   (initial-lookup (ectx-env ctx)))))))
  (cond
    [(stop? head) s]
    [else
     (define b (resolve-head-binding head ctx))
  (cond
    [(eq? b 'ambiguous) (raise-syntax-error 'expand "ambiguous identifier" s)]
    [(not b) (expand-phase-implicit '#%app s ctx)]
    [(core-form-binding? b)
     (if (ectx-only-immediate? ctx)
         s
         (expand-phase-core (binding-payload b) s ctx))]
     [(transformer-binding? b)
      (define out (apply-transformer (binding-payload b) s ctx))
      (if (ectx-only-immediate? ctx) out (expand-phase out (phase-expression-ctx ctx) (sub1 fuel)))]
     [else (expand-phase-implicit '#%app s ctx)])]))

(define (expand-phase-core tag s ctx)
  (case tag
    [(module) (raise-syntax-error 'module "nested modules are not supported" s)]
    [(#%define-values) (expand-phase-define-values s ctx)]
    [(#%letrec-values)
     (raise-syntax-error '#%letrec-values "internal form is not allowed in source" s)]
    [(#%syntax-bindings) (expand-phase-syntax-bindings s ctx)]
    [(#%app) (expand-phase-app s ctx)]
    [(#%datum) s]
    [(#%top)
     (define e (stx-e s))
     (unless (pair? e)
       (raise-syntax-error '#%top "bad #%top form" s))
     (when (eq? (ectx-context ctx) 'module)
       (raise-syntax-error '#%top
                           (format "unbound identifier in module: ~a"
                                   (stx->datum (cdr e)))
                           s))
     s]
    [(quote) (require-arity 'quote s 2) s]
    [(quote-syntax)
     (require-arity 'quote-syntax s 2)
     s]
    [(if) (expand-phase-if s ctx)]
    [(begin) (expand-phase-begin s ctx)]
    [(lambda) (expand-phase-lambda s ctx)]
    [(set!) (expand-phase-set! s ctx)]
    [(syntax-rules) s]
    [(#%string #%utf8 #%bytes #%vector) s]
    [else (raise-syntax-error 'expand (format "unknown core form: ~a" tag) s)]))

(define (require-arity who s n)
  (define els (syntax-list-elements s))
  (unless (and els (= (length els) n))
    (raise-syntax-error who (format "expected ~a elements" n) s))
  els)

(define (expand-phase-implicit name s ctx)
  (cond
    [(ectx-only-immediate? ctx) s]
    [else
     (define form
       (case name
         [(#%app)
          (define els (syntax-list-elements s))
          (unless els
            (raise-syntax-error '#%app "application must be a proper list" s))
          (make-form-syntax '#%app (stx-srcloc s) (stx-scopes s) els)]
         [(#%datum)
          (define hid (stx '#%datum (stx-scopes s) (stx-srcloc s) (hash)))
          (stx (cons hid s) (stx-scopes s) (stx-srcloc s) (stx-props s))]
         [(#%top)
          (define hid (stx '#%top (stx-scopes s) (stx-srcloc s) (hash)))
          (stx (cons hid s) (stx-scopes s) (stx-srcloc s) (stx-props s))]))
     (expand-phase form ctx)]))

;; Add the body's inside-edge scope to expanded forms, but do not walk into
;; quoted syntax: quote/quote-syntax capture their own binding context.
(define (add-body-scope s sc)
  (define (walk x)
    (define e (stx-e x))
    (cond
      [(and (pair? e) (identifier? (car e))
            (memq (stx-e (car e)) '(quote quote-syntax)))
       x]
      [else
       (define e*
         (cond
           [(pair? e) (cons (walk (car e)) (walk (cdr e)))]
           [(vector? e) (for/vector ([y (in-vector e)]) (walk y))]
           [else e]))
       (stx e* (scope-set-add (stx-scopes x) sc)
            (stx-srcloc x) (stx-props x))]))
  (walk s))

(define (phase-expression-ctx ctx)
  (if (eq? (ectx-context ctx) 'expression)
      ctx
      (struct-copy ectx ctx [context 'expression])))

(define (expand-phase-app s ctx)
  (define els (syntax-list-elements s))
  (unless (and els (pair? els))
    (raise-syntax-error '#%app "malformed application" s))
  (define expr-ctx (phase-expression-ctx ctx))
  (make-form-syntax '#%app (stx-srcloc s) (stx-scopes s)
                    (for/list ([x (in-list (cdr els))])
                      (expand-phase x expr-ctx))))

(define (expand-phase-if s ctx)
  (define els (syntax-list-elements s))
  (unless (and els (= (length els) 4))
    (raise-syntax-error 'if "expected (if test then else)" s))
  (define expr-ctx (phase-expression-ctx ctx))
  (make-form-syntax 'if (stx-srcloc s) (stx-scopes s)
                    (for/list ([x (in-list (cdr els))])
                      (expand-phase x expr-ctx))))

(define (expand-phase-begin s ctx)
  (define els (syntax-list-elements s))
  (unless els (raise-syntax-error 'begin "malformed begin" s))
  (define body (cdr els))
  (when (and (null? body)
             (not (memq (ectx-context ctx) '(module top))))
    (raise-syntax-error 'begin "empty begin is only allowed in a definition context" s))
  (define expr-ctx (phase-expression-ctx ctx))
  (make-form-syntax 'begin (stx-srcloc s) (stx-scopes s)
                    (for/list ([x (in-list body)]) (expand-phase x expr-ctx))))

(define (expand-phase-lambda s ctx)
  (define els (syntax-list-elements s))
  (unless (and els (>= (length els) 3))
    (raise-syntax-error 'lambda "expected (lambda (id ...) body ...)" s))
  (define formals-stx (cadr els))
  (define-values (formals rest-id)
    (let loop ([x formals-stx] [acc '()])
      (cond
        [(syntax-null? x) (values (reverse acc) #f)]
        [(syntax-pair? x)
         (define id (syntax-car x))
         (unless (identifier? id)
           (raise-syntax-error 'lambda "lambda formals must be identifiers" formals-stx))
         (loop (syntax-cdr x) (cons id acc))]
        [(identifier? x) (values (reverse acc) x)]
        [else
         (raise-syntax-error 'lambda "lambda formals must be identifiers" formals-stx)])))
  (define all-formals (if rest-id (append formals (list rest-id)) formals))
  (define names (map stx-e all-formals))
  (unless (= (length names) (length (remove-duplicates names)))
    (raise-syntax-error 'lambda "duplicate lambda formal" s))
  (define local-scope (new-scope (ectx-world ctx) 'local))
  (define formals*
    (for/list ([id (in-list formals)]) (add-syntax-scope id local-scope)))
  (define rest-id*
    (and rest-id (add-syntax-scope rest-id local-scope)))
  (define body*
    (for/list ([b (in-list (cddr els))]) (add-syntax-scope b local-scope)))
  (for ([id (in-list (if rest-id* (append formals* (list rest-id*)) formals*))])
    (add-binding! (ectx-world ctx) (stx-scopes id) 'value (stx-e id)
                  (make-binding 'variable (make-key (ectx-world ctx) (stx-e id)))
                  phase-syntax))
  (define body-expanded (expand-phase-body body* ctx))
  (define formals-out
    (if (not rest-id*)
        (syntax-list-rebuild formals* (stx-srcloc formals-stx)
                             (stx-scopes formals-stx))
        (let loop ([xs (reverse formals*)] [tail rest-id*])
          (if (null? xs)
              tail
              (stx (cons (car xs) tail)
                   (stx-scopes formals-stx)
                   (stx-srcloc formals-stx)
                   (stx-props formals-stx))))))
  (make-form-syntax 'lambda (stx-srcloc s) (stx-scopes s)
                    (cons formals-out body-expanded)))


;; Expand the internal form that binds the current syntax-case pattern-variable
;; environment.  It becomes a lexical lambda application; `syntax` templates in
;; the body receive the lexical binder through `ectx-syntax-bindings-id`.
(define (expand-phase-syntax-bindings s ctx)
  (define els (syntax-list-elements s))
  (unless (and els (>= (length els) 3))
    (raise-syntax-error '#%syntax-bindings
                        "expected (#%syntax-bindings ((id depth) ...) body ...)"
                        s))
  (define meta-stx (cadr els))
  (define body (cddr els))
  (define loc (stx-srcloc s))
  (define spec-list (syntax-list-elements meta-stx))
  (unless spec-list
    (raise-syntax-error '#%syntax-bindings
                        "expected a list of (id depth) bindings"
                        meta-stx))
  (define own-pvars
    (for/list ([spec (in-list spec-list)])
      (define se (syntax-list-elements spec))
      (unless (and se (= (length se) 2)
                   (identifier? (car se))
                   (exact-nonnegative-integer? (stx-e (cadr se))))
        (raise-syntax-error '#%syntax-bindings
                            "expected (id depth)"
                            spec))
      (define id (car se))
      (pvar id (stx-e id) (stx-e (cadr se)))))
  (define own-names
    (for/list ([pv (in-list own-pvars)]) (pvar-name pv)))
  (define outer
    (for/list ([pv (in-list (ectx-syntax-pvars ctx))]
               #:unless (memq (pvar-name pv) own-names))
      pv))
  (define pvars (append own-pvars outer))
  (define body-ctx (struct-copy ectx ctx
                                [context 'expression]
                                [syntax-pvars pvars]))
  (define expanded-body (expand-phase-body body body-ctx))
  (cond
    [(null? expanded-body)
     (raise-syntax-error '#%syntax-bindings "missing body expression" s)]
    [(null? (cdr expanded-body)) (car expanded-body)]
    [else
     (make-form-syntax 'begin loc (stx-scopes s) expanded-body)]))

;; Expand a phase body with internal definitions.  This follows the shape of
;; Racket's expand-body: add an inside-edge scope, partially expand to discover
;; definitions, install their bindings, then rewrite to #%letrec-values.
(define (expand-phase-body forms ctx)
  (define body-scope (new-scope (ectx-world ctx) 'local))
  (define forms* (for/list ([f (in-list forms)]) (add-syntax-scope f body-scope)))
  (define expr-ctx (struct-copy ectx ctx [context 'expression]))
  (define clauses-rev '())
  (define exprs-rev '())

  (define (walk! f)
    (define h (add-body-scope (expand-head f ctx) body-scope))
    (define e (syntax-list-elements h))
    (define head (and e (identifier? (car e)) (stx-e (car e))))
    (case head
      [(begin)
       (for ([x (in-list (cdr e))]) (walk! x))]
      [(#%define-values)
       (unless (= (length e) 3)
         (raise-syntax-error '#%define-values "expected (#%define-values (id) rhs)" h))
       (define ids (syntax-list-elements (cadr e)))
       (unless (and ids (= (length ids) 1) (identifier? (car ids)))
         (raise-syntax-error '#%define-values
                             "phase internal definitions support one identifier"
                             h))
       (define id (car ids))
       (add-binding! (ectx-world ctx) (stx-scopes id) 'value (stx-e id)
                     (make-binding 'variable (make-key (ectx-world ctx) (stx-e id)))
                     phase-syntax)
       (set! clauses-rev (cons (list id (caddr e)) clauses-rev))]
      [(#%define-syntaxes)
       (raise-syntax-error '#%define-syntaxes
                           "local macros are not supported; define the macro at module top level"
                           h)]
      [else
       (set! exprs-rev (cons h exprs-rev))]))

  (for ([f (in-list forms*)]) (walk! f))
  (define clauses (reverse clauses-rev))
  (define exprs (reverse exprs-rev))
  (define expanded-exprs
    (for/list ([e (in-list exprs)])
      (add-body-scope (expand-phase e expr-ctx) body-scope)))
  (cond
    [(null? clauses) expanded-exprs]
    [else
     (define expanded-clauses
       (for/list ([cl (in-list clauses)])
         (define id (car cl))
         (define rhs (cadr cl))
         (syntax-list-rebuild
          (list (syntax-list-rebuild (list id) (stx-srcloc id) (stx-scopes id))
                (add-body-scope (expand-phase rhs expr-ctx) body-scope))
          (stx-srcloc id) (stx-scopes id))))
     (define loc (stx-srcloc (car forms*)))
     (define scopes (stx-scopes (car forms*)))
     (list (make-form-syntax '#%letrec-values loc scopes
                             (cons (syntax-list-rebuild expanded-clauses loc scopes)
                                   expanded-exprs)))]))

(define (expand-phase-set! s ctx)
  (define els (require-arity 'set! s 3))
  (match-define (list _ id rhs) els)
  (unless (identifier? id)
    (raise-syntax-error 'set! "set! target must be an identifier" s))
  (define b (resolve-binding id ctx 'value))
  (cond
    [(eq? b 'ambiguous) (raise-syntax-error 'set! "ambiguous set! target" s)]
    [(not b) (raise-syntax-error 'set! "set! target is unbound" id)]
    [(variable-binding? b) (void)]
    [else (raise-syntax-error 'set! "set! target is not a phase variable" id)])
  (make-form-syntax 'set! (stx-srcloc s) (stx-scopes s)
                    (list id (expand-phase rhs (phase-expression-ctx ctx)))))

(define (expand-phase-define-values s ctx)
  (unless (memq (ectx-context ctx) '(module top))
    (raise-syntax-error '#%define-values "definition is not in a definition context" s))
  (define els (require-arity '#%define-values s 3))
  (define ids (syntax-list-elements (cadr els)))
  (unless (and ids (= (length ids) 1) (identifier? (car ids)))
    (raise-syntax-error '#%define-values "only single definitions are supported" s))
  (define id (car ids))
  (add-binding! (ectx-world ctx) (stx-scopes id) 'value (stx-e id)
                (make-binding 'variable (make-key (ectx-world ctx) (stx-e id)))
                phase-syntax)
  (make-form-syntax '#%define-values (stx-srcloc s) (stx-scopes s)
                    (list (syntax-list-rebuild (list id) (stx-srcloc id) (stx-scopes id))
                          (expand-phase (caddr els) (phase-expression-ctx ctx)))))
