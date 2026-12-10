#lang racket/base

;; 01 §5-§8: the hygiene-preserving expander and the 13 core forms.
;;
;; `expand` always returns syntax, never core-expr (S6).  Binding resolution
;; happens only through scope tables; parse later resolves names to keys.

(provide
 (struct-out ectx)
 (struct-out module-ctx)
 (struct-out syntax-exn)
 make-ectx
 expand
 expand-module
 apply-transformer
 flip-syntax-scope
 add-syntax-scope
 local-expand
 raise-syntax-error
 current-expansion-context
 current-introduction-scopes
 make-syntax-list
 syntax-list-elements

 ;; re-exported syntax/scope API used by the rest of the front end
 stx? stx-e stx-scopes stx-srcloc stx-props identifier?
 stx->datum datum->syntax stx->list
 stx-property stx-property-set stx-track-origin
 scope? new-scope add-binding! resolve
 resolve-binding
 binding? binding-kind binding-payload
 scope-set-add scope-set-remove scope-set-flip scope-set-member?)

(require racket/list
         racket/match
         racket/runtime-path
         "../common/api.rkt"
         "../common/api.rkt"
         "./env.rkt"
         "./phase1-env.rkt"
         "../common/api.rkt")

(struct syntax-exn (who msg srcloc form) #:transparent)

(struct module-ctx (path scope lang) #:transparent)

(struct ectx (phase env scopes context module only-immediate? phase1-env intro)
  #:transparent)

(define (make-ectx env
                   #:phase [phase 0]
                   #:scopes [scopes '()]
                   #:context [context 'expression]
                   #:module [module #f]
                   #:only-immediate? [only-immediate? #f]
                   #:phase1-env [phase1-env #f]
                   #:intro [intro '()])
  (ectx phase env scopes context module only-immediate? phase1-env intro))

(define current-expansion-context (make-parameter #f))
(define current-introduction-scopes (make-parameter '()))

(define key-counter 0)
(define (next-local-key)
  (begin0 key-counter (set! key-counter (add1 key-counter))))

;; ---------------------------------------------------------------------------
;; syntax list utilities

(define (syntax-list-elements s)
  (and (stx? s)
       (let loop ([s s] [acc '()])
         (define e (stx-e s))
         (cond [(null? e) (reverse acc)]
               [(pair? e) (loop (cdr e) (cons (car e) acc))]
               [else #f]))))

(define (make-syntax-list elems loc scopes)
  (let loop ([elems (reverse elems)] [out (stx '() scopes loc '())])
    (if (null? elems)
        out
        (loop (cdr elems) (stx (cons (car elems) out) scopes loc '())))))

(define (make-form-syntax head loc scopes args)
  (define hid (stx head scopes loc '()))
  (make-syntax-list (cons hid args) loc scopes))

(define (raise-syntax-error who msg form [loc #f])
  (raise (syntax-exn who msg
                     (or loc (and (stx? form) (stx-srcloc form)))
                     form)))


;; ---------------------------------------------------------------------------
;; scope flips over a whole syntax tree

(define (map-syntax-scopes f s)
  (stx-map (lambda (x) (struct-copy stx x [scopes (f (stx-scopes x))])) s))

(define (flip-syntax-scope s sc)
  (map-syntax-scopes (lambda (ss) (scope-set-flip ss sc)) s))

(define (add-syntax-scope s sc)
  (map-syntax-scopes (lambda (ss) (scope-set-add ss sc)) s))

;; ---------------------------------------------------------------------------
;; dispatch

(define (resolve-binding id ctx [space 'value])
  (resolve id (ectx-phase ctx) space (initial-lookup (ectx-env ctx))))

;; Head positions check the macro space first, then the value space (12 §4.1).
(define (resolve-head-binding id ctx)
  (define b (resolve-binding id ctx 'macro))
  (cond
    [(eq? b 'ambiguous) 'ambiguous]
    [b b]
    [else (resolve-binding id ctx 'value)]))

(define (transformer-binding? b)
  (and (binding? b) (eq? (binding-kind b) 'transformer)))

(define (variable-binding? b)
  (and (binding? b) (eq? (binding-kind b) 'variable)))

(define (expand s ctx)
  (define e (stx-e s))
  (cond
    [(symbol? e) (expand-identifier s ctx)]
    [(and (pair? e) (identifier? (car e))) (expand-form s ctx)]
    [(or (pair? e) (null? e)) (expand-implicit '#%app s ctx)]
    [else (expand-implicit '#%datum s ctx)]))

(define (expand-identifier s ctx)
  (define b (resolve-binding s ctx 'value))
  (cond
    [(eq? b 'ambiguous) (raise-syntax-error 'expand "ambiguous identifier" s)]
    [(not b)
     (if (eq? (ectx-context ctx) 'module)
         (raise-syntax-error 'expand
                       (format "unbound identifier in module: ~a" (stx-e s))
                       s)
         (expand-implicit '#%top s ctx))]
    [(core-form-binding? b)
     (raise-syntax-error 'expand "core form used as an identifier" s)]
    [(transformer-binding? b)
     (define out (apply-transformer (binding-payload b) s ctx))
     (if (ectx-only-immediate? ctx) out (expand out ctx))]
    [else s]))

(define (expand-form s ctx)
  (define e (stx-e s))
  (define head (car e))
  (define b (resolve-head-binding head ctx))
  (cond
    [(eq? b 'ambiguous) (raise-syntax-error 'expand "ambiguous identifier" s)]
    [(not b)
     (expand-implicit '#%app s ctx)]
    [(core-form-binding? b)
     (if (ectx-only-immediate? ctx)
         s
         (expand-core-form (binding-payload b) s ctx))]
    [(transformer-binding? b)
     (define out (apply-transformer (binding-payload b) s ctx))
     (if (ectx-only-immediate? ctx) out (expand out ctx))]
    [else (expand-implicit '#%app s ctx)]))

;; Expand only the head position until it is a core form or a non-macro
;; binding.  Used by the module-body first pass (01 §8.1).
(define (expand-head s ctx)
  (let loop ([s s] [fuel 10000])
    (when (zero? fuel)
      (raise-syntax-error 'expand "macro expansion does not terminate" s))
    (define e (stx-e s))
    (if (and (pair? e) (identifier? (car e)))
        (let ([b (resolve-head-binding (car e) ctx)])
          (cond
            [(transformer-binding? b)
             (loop (apply-transformer (binding-payload b) s ctx) (sub1 fuel))]
            [else s]))
        s)))

(define (expand-implicit name s ctx)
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
          ;; preserve the dotted form (#%datum . d)
          (define hid (stx '#%datum (stx-scopes s) (stx-srcloc s) '()))
          (stx (cons hid s) (stx-scopes s) (stx-srcloc s) '())]
         [(#%top)
          (define hid (stx '#%top (stx-scopes s) (stx-srcloc s) '()))
          (stx (cons hid s) (stx-scopes s) (stx-srcloc s) '())]))
     (expand form ctx)]))

;; ---------------------------------------------------------------------------
;; macros

(define (transformer-procedure t)
  (if (and (pair? t) (module-symbol? (car t)) (procedure? (cdr t)))
      (cdr t)
      t))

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
  (define b
    (let ([e (stx-e s)])
      (and (pair? e) (identifier? (car e))
           (resolve-head-binding (car e) ctx))))
  (cond
    [(transformer-binding? b)
     (local-expand (apply-transformer (binding-payload b) s ctx) ctx)]
    [else s]))

;; ---------------------------------------------------------------------------
;; core forms

(define (require-arity who s n)
  (define els (syntax-list-elements s))
  (unless (and els (= (length els) n))
    (raise-syntax-error who (format "expected ~a elements" n) s))
  els)

(define (expand-core-form tag s ctx)
  (case tag
    [(module) (expand-module-syntax s ctx)]
    [(#%define-values) (expand-define-values s ctx)]
    [(#%define-syntaxes) (expand-define-syntaxes s ctx)]
    [(begin-for-syntax) (expand-begin-for-syntax s ctx)]
    [(#%app) (expand-app s ctx)]
    [(#%datum) (expand-datum s ctx)]
    [(#%top) (expand-top-reference s ctx)]
    [(quote) (expand-quote s ctx)]
    [(quote-syntax) (expand-quote-syntax s ctx)]
    [(if) (expand-if s ctx)]
    [(begin) (expand-begin s ctx)]
    [(lambda) (expand-lambda s ctx)]
    [(set!) (expand-set! s ctx)]
    [else (raise-syntax-error 'expand (format "unknown core form: ~a" tag) s)]))

(define (expand-datum s ctx)
  ;; (#%datum . d): d is not expanded.
  s)

(define (make-atom-syntax d loc scopes)
  (stx d scopes loc '()))
(define (make-dotted-form head datum loc scopes)
  (define hid (stx head scopes loc '()))
  (stx (cons hid datum) scopes loc '()))

(define (expand-top-reference s ctx)
  (define e (stx-e s))
  (unless (pair? e)
    (raise-syntax-error '#%top "bad #%top form" s))
  ;; The dotted tail is the original identifier, already carrying scopes.
  (when (eq? (ectx-context ctx) 'module)
    (raise-syntax-error '#%top
                  (format "unbound identifier in module: ~a"
                          (stx->datum (cdr e)))
                  s))
  s)

(define (expand-quote s ctx)
  (require-arity 'quote s 2)
  s)

(define (expand-quote-syntax s ctx)
  (require-arity 'quote-syntax s 2)
  (unless (= (ectx-phase ctx) 1)
    (raise-syntax-error 'quote-syntax "quote-syntax is only valid at phase 1" s))
  s)

(define (expand-app s ctx)
  (define els (syntax-list-elements s))
  (unless (and els (pair? els))
    (raise-syntax-error '#%app "malformed application" s))
  (define expanded (for/list ([x (in-list (cdr els))]) (expand x ctx)))
  (make-form-syntax '#%app (stx-srcloc s) (stx-scopes s) expanded))

(define (expand-if s ctx)
  (define els (syntax-list-elements s))
  (unless (and els (or (= (length els) 3) (= (length els) 4)))
    (raise-syntax-error 'if "expected (if test then [else])" s))
  (match els
    [(list _ test then)
     (make-form-syntax 'if (stx-srcloc s) (stx-scopes s)
                (list (expand test ctx)
                      (expand then ctx)
                      (make-dotted-form '#%datum
                                   (make-atom-syntax #f (stx-srcloc s) (stx-scopes s))
                                   (stx-srcloc s) (stx-scopes s))))]
    [(list _ test then else)
     (make-form-syntax 'if (stx-srcloc s) (stx-scopes s)
                (list (expand test ctx) (expand then ctx) (expand else ctx)))]))

(define (expand-begin s ctx)
  (define els (syntax-list-elements s))
  (unless els (raise-syntax-error 'begin "malformed begin" s))
  (define body (cdr els))
  (when (and (null? body)
             (not (memq (ectx-context ctx) '(module top))))
    (raise-syntax-error 'begin "empty begin is only allowed in a definition context" s))
  (make-form-syntax 'begin (stx-srcloc s) (stx-scopes s)
             (for/list ([x (in-list body)]) (expand x ctx))))

(define (expand-lambda s ctx)
  (define els (syntax-list-elements s))
  (unless (and els (>= (length els) 3))
    (raise-syntax-error 'lambda "expected (lambda (id ...) body ...)" s))
  (define formals (syntax-list-elements (cadr els)))
  (unless (and formals (andmap identifier? formals))
    (raise-syntax-error 'lambda "lambda formals must be a proper list of identifiers" s))
  (define names (map stx-e formals))
  (when (not (= (length names) (length (remove-duplicates names))))
    (raise-syntax-error 'lambda "duplicate lambda formal" s))

  (define local-scope (new-scope 'local))
  (define formals* (for/list ([id (in-list formals)]) (add-syntax-scope id local-scope)))
  (define body* (for/list ([b (in-list (cddr els))])
                  (add-syntax-scope b local-scope)))

  ;; letrec not needed: bind formal keys before expanding the body.
  (for ([id (in-list formals*)])
    (add-binding! (stx-scopes id) 'value (stx-e id)
                  (binding 'variable (next-local-key))
                  (ectx-phase ctx)))

  (define expanded-body (for/list ([b (in-list body*)]) (expand b ctx)))
  (make-form-syntax 'lambda (stx-srcloc s) (stx-scopes s)
             (cons (make-syntax-list formals* (stx-srcloc (cadr els)) (stx-scopes (cadr els)))
                   expanded-body)))

(define (expand-set! s ctx)
  (define els (require-arity 'set! s 3))
  (match-define (list _ id rhs) els)
  (unless (identifier? id)
    (raise-syntax-error 'set! "set! target must be an identifier" s))
  (define b (resolve-binding id ctx 'value))
  (cond
    [(eq? b 'ambiguous) (raise-syntax-error 'set! "ambiguous set! target" s)]
    [(not b) (raise-syntax-error 'set! "set! target is unbound" id)]
    [(variable-binding? b) (void)]
    [(primitive-binding? b) (raise-syntax-error 'set! "cannot set! a primitive" id)]
    [else (raise-syntax-error 'set! "set! target is not a variable" id)])
  (make-form-syntax 'set! (stx-srcloc s) (stx-scopes s)
             (list id (expand rhs ctx))))

(define (definition-head s ctx)
  (define els (require-arity '#%define-values s 3))
  (match-define (list _ ids rhs) els)
  (define idlist (syntax-list-elements ids))
  (unless (and idlist (= (length idlist) 1) (identifier? (car idlist)))
    (raise-syntax-error '#%define-values "v1 only supports a single defined identifier" s))
  (values (car idlist) rhs))

(define (reserved-module-name? sym)
  (memq sym '(require provide layout-bind override)))

(define (check-not-reserved-module-name! id)
  (when (and (identifier? id) (reserved-module-name? (stx-e id)))
    (raise-syntax-error 'module "reserved module protocol name" id)))

(define (syntax-core-form-tag id ctx)
  (define b (resolve-binding id ctx 'value))
  (and (binding? b) (core-form-binding? b) (binding-payload b)))

(define (lambda-rhs? rhs ctx)
  (define els (syntax-list-elements rhs))
  (and els
       (pair? els)
       (identifier? (car els))
       (eq? (syntax-core-form-tag (car els) ctx) 'lambda)))

(define (bind-definition! id ctx [kind 'variable] [override? #f])
  (define key
    (if (and (= (ectx-phase ctx) 0)
             (ectx-module ctx)
             (memq (ectx-context ctx) '(module top)))
        (make-module-symbol
         (make-label-chain (list (module-ctx-path (ectx-module ctx)) (stx-e id)))
         'value
         kind
         value-type)
        (next-local-key)))
  (add-binding! (stx-scopes id) 'value (stx-e id)
                (binding 'variable key)
                (ectx-phase ctx)
                override?)
  key)

(define (definition-macro-symbol id ctx)
  (and (= (ectx-phase ctx) 0)
       (ectx-module ctx)
       (memq (ectx-context ctx) '(module top))
       (make-module-symbol
        (make-label-chain (list (module-ctx-path (ectx-module ctx)) (stx-e id)))
        'macro
        'macro
        macro-type)))

(define (expand-define-values s ctx [override? #f])
  (unless (memq (ectx-context ctx) '(module top))
    (raise-syntax-error '#%define-values "definition is not in a definition context" s))
  (define-values (id rhs) (definition-head s ctx))
  (check-not-reserved-module-name! id)
  (bind-definition! id ctx (if (lambda-rhs? rhs ctx) 'procedure 'variable) override?)
  (define rhs* (expand rhs ctx))
  (make-form-syntax '#%define-values (stx-srcloc s) (stx-scopes s)
             (list (make-syntax-list (list id) (stx-srcloc id) (stx-scopes id))
                   rhs*)))

(define (expand-define-syntaxes s ctx [override? #f])
  (unless (= (ectx-phase ctx) 0)
    (raise-syntax-error '#%define-syntaxes "#%define-syntaxes is only valid at phase 0" s))
  (unless (memq (ectx-context ctx) '(module top))
    (raise-syntax-error '#%define-syntaxes "definition is not in a definition context" s))
  (define els (require-arity '#%define-syntaxes s 3))
  (match-define (list _ ids rhs) els)
  (define idlist (syntax-list-elements ids))
  (unless (and idlist (andmap identifier? idlist))
    (raise-syntax-error '#%define-syntaxes "expected a list of identifiers" s))
  (for-each check-not-reserved-module-name! idlist)
  (define phase1-ctx (struct-copy ectx ctx [phase 1]))
  (define rhs* (expand rhs phase1-ctx))
  (define proc (evaluate-phase1 rhs* phase1-ctx))
  (for ([id (in-list idlist)])
    (define macro-ms (definition-macro-symbol id ctx))
    (add-binding! (stx-scopes id) 'macro (stx-e id)
                  (binding 'transformer
                           (if macro-ms (cons macro-ms proc) proc))
                  (ectx-phase ctx)
                  override?))
  (make-form-syntax '#%define-syntaxes (stx-srcloc s) (stx-scopes s)
             (list ids rhs*)))

(define (expand-begin-for-syntax s ctx)
  (unless (= (ectx-phase ctx) 0)
    (raise-syntax-error 'begin-for-syntax "begin-for-syntax is only valid at phase 0" s))
  (define els (syntax-list-elements s))
  (unless els (raise-syntax-error 'begin-for-syntax "malformed begin-for-syntax" s))
  (define phase1-ctx (struct-copy ectx ctx [phase 1]))
  (define defs
    (for/list ([form (in-list (cdr els))])
      (define h (expand-head form phase1-ctx))
      (define e (stx-e h))
      (unless (and (pair? e) (identifier? (car e))
                   (eq? (binding-payload (resolve-binding (car e) phase1-ctx 'value)) '#%define-values))
        (raise-syntax-error 'begin-for-syntax "body must contain only #%define-values" form))
      (define-values (id rhs) (definition-head h phase1-ctx))
      (list id rhs h)))
  ;; Letrec order: bind every phase-1 name before expanding any RHS (S5).
  (define keys
    (for/list ([d (in-list defs)])
      (bind-definition! (car d) phase1-ctx)))
  (define expanded-body
    (for/list ([d (in-list defs)] [key (in-list keys)])
      (match-define (list id rhs h) d)
      (define rhs* (expand rhs phase1-ctx))
      (define v (evaluate-phase1 rhs* phase1-ctx))
      (define-phase1-variable! phase1-ctx key v)
      (make-form-syntax '#%define-values (stx-srcloc h) (stx-scopes h)
                 (list (make-syntax-list (list id) (stx-srcloc id) (stx-scopes id))
                       rhs*))))
  (make-form-syntax 'begin-for-syntax (stx-srcloc s) (stx-scopes s) expanded-body))

;; ---------------------------------------------------------------------------
;; module

(define (expand-module-syntax s ctx)
  (unless (eq? (ectx-context ctx) 'top)
    (raise-syntax-error 'module "module is only valid at top" s))
  (define els (syntax-list-elements s))
  (unless (and els (>= (length els) 4))
    (raise-syntax-error 'module "expected (module path lang form ...)" s))
  (match-define (list _ path lang body ...) els)
  (unless (symbol? (stx-e path))
    (raise-syntax-error 'module "module path must be a symbol" path))
  (unless (memq (stx-e lang) '(scheme rt))
    (raise-syntax-error 'module
                        (format "unknown module language: ~a" (stx->datum lang))
                        lang))
  (when (eq? (stx-e lang) 'rt)
    (raise-syntax-error 'module "the rt front end is not implemented yet" lang))

  (define module-scope (new-scope 'module))
  (define body* (for/list ([f (in-list body)]) (add-syntax-scope f module-scope)))
  (define mctx (module-ctx (stx-e path) module-scope (stx-e lang)))
  (define phase1-env (make-phase1-frame))
  (define mectx (make-ectx (ectx-env ctx)
                           #:context 'module
                           #:module mctx
                           #:phase1-env phase1-env))
  (define scanned (scan-module-body body* mectx))
  (define expanded
    (for/list ([item (in-list scanned)])
      (match item
        [(list 'define id rhs)
         (define rhs* (expand rhs mectx))
         (make-form-syntax '#%define-values (stx-srcloc rhs) (stx-scopes rhs)
                           (list (make-syntax-list (list id) (stx-srcloc id) (stx-scopes id))
                                 rhs*))]
        [(list 'expr e) (expand e mectx)]
        [(list 'syntaxes form) form]
        [(list 'begin-for-syntax form) form])))
  (make-form-syntax 'module (stx-srcloc s) (stx-scopes s)
                    (append (list path lang) expanded)))

(define (scan-module-body body ctx)
  (define items '())
  (define (emit! x) (set! items (cons x items)))
  (define (remove-value-definition! name)
    (set! items
          (filter (lambda (item)
                    (not (and (list? item)
                              (eq? (car item) 'define)
                              (eq? (stx-e (cadr item)) name))))
                  items)))
  (define (remove-syntax-definition! names)
    (set! items
          (filter-map
           (lambda (item)
             (cond
               [(and (list? item) (eq? (car item) 'syntaxes))
                (define form (cadr item))
                (define els (syntax-list-elements form))
                (define ids (and els (syntax-list-elements (cadr els))))
                (cond
                  [(not (and els ids (= (length els) 3))) item]
                  [else
                   (define keep
                     (filter (lambda (id) (not (memq (stx-e id) names))) ids))
                   (cond
                     [(= (length keep) (length ids)) item]
                     [(null? keep) #f]
                     [else
                      (list 'syntaxes
                            (make-form-syntax
                             '#%define-syntaxes
                             (stx-srcloc form)
                             (stx-scopes form)
                             (list (make-syntax-list
                                    keep
                                    (stx-srcloc (cadr els))
                                    (stx-scopes (cadr els)))
                                   (caddr els))))])])]
               [else item]))
           items)))
  (define (handle-override! h)
    (define els (syntax-list-elements h))
    (unless (and els (= (length els) 2))
      (raise-syntax-error 'override "expected (override <binding-form>)" h))
    (define inner (cadr els))
    (define ih (expand-head inner ctx))
    (define ie (stx-e ih))
    (define tag
      (and (pair? ie) (identifier? (car ie))
           (let ([b (resolve-head-binding (car ie) ctx)])
             (and (core-form-binding? b) (binding-payload b)))))
    (case tag
      [(#%define-values)
       (define-values (id rhs) (definition-head ih ctx))
       (check-not-reserved-module-name! id)
       (remove-value-definition! (stx-e id))
       (bind-definition! id ctx
                         (if (lambda-rhs? rhs ctx) 'procedure 'variable)
                         #t)
       (emit! (list 'define id rhs))]
      [(#%define-syntaxes)
       (define idlist (syntax-list-elements (cadr (syntax-list-elements ih))))
       (unless idlist
         (raise-syntax-error '#%define-syntaxes "expected an identifier list" ih))
       (remove-syntax-definition! (map stx-e idlist))
       (emit! (list 'syntaxes (expand-define-syntaxes ih ctx #t)))]
      [else
       (raise-syntax-error
        'override
        "override currently supports #%define-values and #%define-syntaxes only"
        h)]))
  (define (walk! forms)
    (for ([f (in-list forms)])
      (define raw-head
        (let ([e (stx-e f)])
          (and (pair? e) (identifier? (car e)) (stx-e (car e)))))
      (cond
        [(eq? raw-head 'override) (handle-override! f)]
        [else
         (define h (expand-head f ctx))
         (define e (stx-e h))
         (define head
           (and (pair? e) (identifier? (car e)) (stx-e (car e))))
         (cond
           [(eq? head 'override) (handle-override! h)]
           [else
            (define tag
              (and (pair? e) (identifier? (car e))
                   (let ([b (resolve-head-binding (car e) ctx)])
                     (and (core-form-binding? b) (binding-payload b)))))
            (case tag
              [(module) (raise-syntax-error 'module "nested modules are not supported" h)]
              [(begin)
               (define els (syntax-list-elements h))
               (unless els (raise-syntax-error 'begin "malformed begin" h))
               (walk! (cdr els))]
              [(#%define-values)
               (define-values (id rhs) (definition-head h ctx))
               (check-not-reserved-module-name! id)
               (bind-definition! id ctx (if (lambda-rhs? rhs ctx) 'procedure 'variable))
               (emit! (list 'define id rhs))]
              [(#%define-syntaxes)
               (emit! (list 'syntaxes (expand-define-syntaxes h ctx)))]
              [(begin-for-syntax)
               (emit! (list 'begin-for-syntax (expand-begin-for-syntax h ctx)))]
              [else (emit! (list 'expr h))])])])))
  (walk! body)
  (reverse items))

(define (expand-module s)
  (expand-module-syntax s (make-ectx (make-initial-env) #:context 'top)))

;; ---------------------------------------------------------------------------
;; phase-1 evaluation (delegated to eval.rkt to keep the expander independent)

(define-runtime-path eval-path "./eval.rkt")
(define-runtime-path prim-path "./prim.rkt")

(define (evaluate-phase1 stx ctx)
  (define eval-mod (dynamic-require eval-path 'eval-for-syntax))
  (eval-mod stx ctx (or (ectx-phase1-env ctx) (make-phase1-frame))
            (make-phase1-primitive-table)))

(define (define-phase1-variable! ctx key value)
  (define frame (or (ectx-phase1-env ctx) (error 'define-phase1-variable! "no phase-1 frame")))
  (eval-frame-define! frame key value))

(define (make-phase1-primitive-table)
  (define make-prims (dynamic-require prim-path 'make-phase1-primitives))
  (make-prims))
