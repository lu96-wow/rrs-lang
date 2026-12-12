#lang racket/base
(require "../types/api.rkt")

;; 0019 three-stream front end: common syntax expander.
;;
;; This file is deliberately language-neutral at phase 0:
;;
;;   * it expands macros wherever they appear in the syntax tree;
;;   * it processes only the generic module protocol
;;     (module / begin / require / provide / override /
;;      #%define-syntaxes / begin-for-syntax / layout-bind / bind-rt-entry);
;;   * it leaves language forms (`define-var`, `let`, `region`, `label`, ...)
;;     untouched in the syntax stream.
;;
;; It does NOT know any language's core forms, binders, parser, or type checker.
;; Local value/type binder scopes are established later by each language's
;; declaration pass, using the same common scope tables.
;;
;; Phase 1 (the macro language) remains Scheme-like: the existing phase-1
;; evaluator expects `#%app`, `#%datum`, `lambda`, `if`, etc.

(provide
 (struct-out ectx)
 (struct-out module-ctx)
 (struct-out syntax-exn)
 (struct-out module-expansion)
 make-ectx
 expand
 expand-module
 expand-head
 apply-transformer
 flip-syntax-scope
 add-syntax-scope
 local-expand
 raise-syntax-error
 current-expansion-context
 current-introduction-scopes
 make-syntax-list
 make-form-syntax
 syntax-list-elements
 resolve-binding
 resolve-head-binding

 ;; re-exported syntax/scope API used by the rest of the front end
 stx? stx-e stx-scopes stx-srcloc stx-props identifier?
 stx->datum datum->syntax stx->list
 stx-property stx-property-set stx-track-origin
 scope? new-scope add-binding! resolve
 binding? binding-kind binding-payload binding-hname
 scope-set-add scope-set-remove scope-set-flip scope-set-member?)

(require racket/list
         racket/match
         racket/runtime-path
         "../common/api.rkt"
         "initial-env.rkt"
         "phase1-env.rkt")

(struct syntax-exn (who msg srcloc form) #:transparent)

(struct module-ctx (path scope lang) #:transparent)

(struct ectx (phase env scopes context module only-immediate? phase1-env intro)
  #:transparent)

;; One module expansion, i.e. the three streams produced by 0019.
(struct module-expansion
  (path lang syntax-stream requires provides protocol
        local-macros imported-macros)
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

(define (next-local-key)
  (make-key 'local))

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
;; binding lookup

(define (resolve-binding id ctx [space 'value])
  (resolve id (ectx-phase ctx) space (initial-lookup (ectx-env ctx))))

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

(define (core-form-binding? b)
  (and (binding? b) (eq? (binding-kind b) 'core-form)))

;; ---------------------------------------------------------------------------
;; public expansion entry

(define (expand s ctx)
  (if (= (ectx-phase ctx) 1)
      (expand-phase1 s ctx)
      (expand-generic s ctx)))

;; ---------------------------------------------------------------------------
;; generic phase-0 expansion

(define (expand-generic s ctx)
  (define e (stx-e s))
  (cond
    [(symbol? e)
     (define b (resolve-binding s ctx 'macro))
     (cond
       [(eq? b 'ambiguous) (raise-syntax-error 'expand "ambiguous macro identifier" s)]
       [(transformer-binding? b) (expand-generic (apply-transformer (binding-payload b) s ctx) ctx)]
       [else s])]
    [(pair? e)
     (define head (car e))
     (cond
       [(and (identifier? head)
             (transformer-binding? (resolve-head-binding head ctx)))
        (expand-generic
         (apply-transformer
          (binding-payload (resolve-head-binding head ctx)) s ctx)
         ctx)]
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
  (define e (stx-e s))
  (cond
    [(null? e) s]
    [(pair? e)
     (stx (cons (expand-generic (car e) ctx)
                (expand-generic-tail (cdr e) ctx))
          (stx-scopes s) (stx-srcloc s) (stx-props s))]
    [else (expand-generic s ctx)]))

(define (expand-generic-tail s ctx)
  (define e (stx-e s))
  (cond
    [(null? e) s]
    [(pair? e)
     (stx (cons (expand-generic (car e) ctx)
                (expand-generic-tail (cdr e) ctx))
          (stx-scopes s) (stx-srcloc s) (stx-props s))]
    [else (expand-generic s ctx)]))

(define (expand-generic-core tag s ctx)
  (case tag
    [(quote quote-syntax #%datum) s]
    [(begin)
     (define els (syntax-list-elements s))
     (unless els (raise-syntax-error 'begin "malformed begin" s))
     (make-form-syntax 'begin (stx-srcloc s) (stx-scopes s)
                       (for/list ([x (in-list (cdr els))])
                         (expand-generic x ctx)))]
    [(#%define-syntaxes)
     (expand-define-syntaxes s ctx)]
    [(begin-for-syntax)
     (expand-begin-for-syntax s ctx)]
    [(module)
     (raise-syntax-error 'module "nested modules are not supported" s)]
    [(require provide override layout-bind bind-rt-entry)
     ;; handled by the module walker; leave the form intact
     s]
    [else
     (raise-syntax-error 'expand (format "unknown generic core form: ~a" tag) s)]))

;; Expand only macro heads.  Language forms are not interpreted.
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

;; ---------------------------------------------------------------------------
;; macro application

(define (transformer-procedure t)
  (if (and (pair? t) (procedure? (cdr t))) (cdr t) t))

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
;; phase-0 module walking

(define (expand-module s [require-handler #f]
                      #:prelude-macros [prelude-macros (hash)])
  (expand-module-syntax s
                        (make-ectx (make-initial-env) #:context 'top)
                        #:require-handler require-handler
                        #:prelude-macros prelude-macros))

;; `prelude-macros` is language-owned data: a table of phase-0 transformer
;; procedures installed in a fresh prelude scope that is outside the module
;; scope.  User module definitions therefore shadow prelude macros through the
;; normal scope-set ordering; the common expander still never calls a language
;; parser/typechecker.  An empty table keeps the old generic behavior.
(define (expand-module-syntax s ctx
                              #:require-handler [require-handler #f]
                              #:prelude-macros [prelude-macros (hash)])
  (unless (eq? (ectx-context ctx) 'top)
    (raise-syntax-error 'module "module is only valid at top" s))
  (define els (syntax-list-elements s))
  (unless (and els (>= (length els) 4))
    (raise-syntax-error 'module "expected (module path lang form ...)" s))
  (match-define (list _ path lang body ...) els)
  (unless (symbol? (stx-e path))
    (raise-syntax-error 'module "module path must be a symbol" path))
  (unless (symbol? (stx-e lang))
    (raise-syntax-error 'module "module language must be a symbol" lang))

  (define module-scope (new-scope 'module))
  (define prelude-scope
    (and (hash? prelude-macros)
         (positive? (hash-count prelude-macros))
         (new-scope 'prelude)))
  (define body*
    (for/list ([f (in-list body)])
      (define f* (if prelude-scope (add-syntax-scope f prelude-scope) f))
      (add-syntax-scope f* module-scope)))
  (define mctx (module-ctx (stx-e path) module-scope (stx-e lang)))
  (define mectx (make-ectx (ectx-env ctx)
                           #:context 'module
                           #:module mctx
                           #:phase1-env (make-phase1-frame)))

  (define syntax-rev '())
  (define requires-rev '())
  (define provides-rev '())
  (define protocol-rev '())
  (define local-macros (make-hash))
  (define imported-macros (make-hash))

  (when prelude-scope
    (for ([(name proc) (in-hash prelude-macros)])
      (define b (if (binding? proc) proc (make-binding 'transformer proc)))
      (add-binding! (scope-set-add empty-scope-set prelude-scope)
                    'macro name b 0)))

  (define (install-macro! name proc override?)
    (add-binding! (scope-set-add empty-scope-set module-scope)
                  'macro name (make-binding 'transformer proc)
                  0 override?)
    (hash-set! imported-macros name proc))

  (define (install-require! h override?)
    (define imports (if require-handler (require-handler h override?) (hash)))
    (unless (hash? imports)
      (raise-syntax-error 'require "require handler must return a macro table" h))
    (for ([(name proc) (in-hash imports)])
      (install-macro! name proc override?)))

  (define (record-defined-macros! h)
    (define els (syntax-list-elements h))
    (define ids (and els (syntax-list-elements (cadr els))))
    (when ids
      (for ([id (in-list ids)])
        (define b (resolve-binding id mectx 'macro))
        (when (transformer-binding? b)
          (hash-set! local-macros (stx-e id) (binding-payload b))))))

  (define (emit-protocol! kind form)
    (set! protocol-rev (cons (list kind form) protocol-rev)))

  (define (handle-override! h)
    (define oels (syntax-list-elements h))
    (unless (and oels (= (length oels) 2))
      (raise-syntax-error 'override "expected (override <binding-form>)" h))
    (define ih (expand-head (cadr oels) mectx))
    (define ie (stx-e ih))
    (define head (and (pair? ie) (identifier? (car ie)) (stx-e (car ie))))
    (case head
      [(#%define-syntaxes) (expand-define-syntaxes ih mectx #t)]
      [(require)
       (install-require! ih #t)
       (set! requires-rev (cons (list 'override ih) requires-rev))]
      [(provide) (set! provides-rev (cons (list 'override ih) provides-rev))]
      [(layout-bind) (emit-protocol! 'override-layout-bind ih)]
      [(bind-rt-entry) (emit-protocol! 'override-bind-rt-entry ih)]
      [(begin)
       (define bes (syntax-list-elements ih))
       (unless bes (raise-syntax-error 'begin "malformed begin" ih))
       (for ([f (in-list (cdr bes))]) (walk! f))]
      [else
       ;; Language-level override: keep the wrapper for the language pass.
       (define expanded (expand-generic ih mectx))
       (set! syntax-rev
             (cons (make-form-syntax 'override (stx-srcloc h) (stx-scopes h)
                                     (list expanded))
                   syntax-rev))]))

  (define (walk! f)
    (define h (expand-head f mectx))
    (define e (stx-e h))
    (define head (and (pair? e) (identifier? (car e)) (stx-e (car e))))
    (case head
      [(begin)
       (define els* (syntax-list-elements h))
       (unless els* (raise-syntax-error 'begin "malformed begin" h))
       (for ([x (in-list (cdr els*))]) (walk! x))]
      [(override) (handle-override! h)]
      [(require)
       (install-require! h #f)
       (set! requires-rev (cons h requires-rev))]
      [(provide) (set! provides-rev (cons h provides-rev))]
      [(layout-bind) (emit-protocol! 'layout-bind h)]
      [(bind-rt-entry) (emit-protocol! 'bind-rt-entry h)]
      [(#%define-syntaxes)
       (expand-define-syntaxes h mectx)
       (record-defined-macros! h)]
      [(begin-for-syntax) (expand-begin-for-syntax h mectx)]
      [else
       (set! syntax-rev (cons (expand-generic h mectx) syntax-rev))]))

  (for ([f (in-list body*)]) (walk! f))
  (module-expansion (stx-e path) (stx-e lang)
                    (reverse syntax-rev)
                    (reverse requires-rev)
                    (reverse provides-rev)
                    (reverse protocol-rev)
                    local-macros
                    imported-macros))

;; ---------------------------------------------------------------------------
;; phase 1: Scheme-like macro language

(define (expand-phase1 s ctx)
  (define e (stx-e s))
  (cond
    [(symbol? e) (expand-phase1-identifier s ctx)]
    [(and (pair? e) (identifier? (car e))) (expand-phase1-form s ctx)]
    [(or (pair? e) (null? e)) (expand-phase1-implicit '#%app s ctx)]
    [else (expand-phase1-implicit '#%datum s ctx)]))

(define (expand-phase1-identifier s ctx)
  (define b (resolve-binding s ctx 'value))
  (cond
    [(eq? b 'ambiguous) (raise-syntax-error 'expand "ambiguous identifier" s)]
    [(not b)
     (if (eq? (ectx-context ctx) 'module)
         (raise-syntax-error 'expand
                             (format "unbound identifier in module: ~a" (stx-e s))
                             s)
         (expand-phase1-implicit '#%top s ctx))]
    [(core-form-binding? b)
     (raise-syntax-error 'expand "core form used as an identifier" s)]
    [(transformer-binding? b)
     (define out (apply-transformer (binding-payload b) s ctx))
     (if (ectx-only-immediate? ctx) out (expand-phase1 out ctx))]
    [else s]))

(define (expand-phase1-form s ctx)
  (define e (stx-e s))
  (define head (car e))
  (define b (resolve-head-binding head ctx))
  (cond
    [(eq? b 'ambiguous) (raise-syntax-error 'expand "ambiguous identifier" s)]
    [(not b) (expand-phase1-implicit '#%app s ctx)]
    [(core-form-binding? b)
     (if (ectx-only-immediate? ctx)
         s
         (expand-phase1-core (binding-payload b) s ctx))]
    [(transformer-binding? b)
     (define out (apply-transformer (binding-payload b) s ctx))
     (if (ectx-only-immediate? ctx) out (expand-phase1 out ctx))]
    [else (expand-phase1-implicit '#%app s ctx)]))

(define (expand-phase1-core tag s ctx)
  (case tag
    [(module) (raise-syntax-error 'module "nested modules are not supported" s)]
    [(#%define-values) (expand-define-values s ctx)]
    [(#%define-syntaxes)
     (raise-syntax-error '#%define-syntaxes "definition is not allowed at phase 1" s)]
    [(begin-for-syntax)
     (raise-syntax-error 'begin-for-syntax "begin-for-syntax is only valid at phase 0" s)]
    [(#%app) (expand-app s ctx)]
    [(#%datum) s]
    [(#%top) (expand-top-reference s ctx)]
    [(quote) (require-arity 'quote s 2) s]
    [(quote-syntax)
     (require-arity 'quote-syntax s 2)
     (unless (= (ectx-phase ctx) 1)
       (raise-syntax-error 'quote-syntax "quote-syntax is only valid at phase 1" s))
     s]
    [(if) (expand-if s ctx)]
    [(begin) (expand-begin s ctx)]
    [(lambda) (expand-lambda s ctx)]
    [(set!) (expand-set! s ctx)]
    [else (raise-syntax-error 'expand (format "unknown core form: ~a" tag) s)]))

(define (expand-phase1-implicit name s ctx)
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
          (define hid (stx '#%datum (stx-scopes s) (stx-srcloc s) '()))
          (stx (cons hid s) (stx-scopes s) (stx-srcloc s) '())]
         [(#%top)
          (define hid (stx '#%top (stx-scopes s) (stx-srcloc s) '()))
          (stx (cons hid s) (stx-scopes s) (stx-srcloc s) '())]))
     (expand-phase1 form ctx)]))

(define (require-arity who s n)
  (define els (syntax-list-elements s))
  (unless (and els (= (length els) n))
    (raise-syntax-error who (format "expected ~a elements" n) s))
  els)

(define (expand-top-reference s ctx)
  (define e (stx-e s))
  (unless (pair? e)
    (raise-syntax-error '#%top "bad #%top form" s))
  (when (eq? (ectx-context ctx) 'module)
    (raise-syntax-error '#%top
                        (format "unbound identifier in module: ~a"
                                (stx->datum (cdr e)))
                        s))
  s)

(define (expand-app s ctx)
  (define els (syntax-list-elements s))
  (unless (and els (pair? els))
    (raise-syntax-error '#%app "malformed application" s))
  (define expanded (for/list ([x (in-list (cdr els))]) (expand-phase1 x ctx)))
  (make-form-syntax '#%app (stx-srcloc s) (stx-scopes s) expanded))

(define (expand-if s ctx)
  (define els (syntax-list-elements s))
  (unless (and els (= (length els) 4))
    (raise-syntax-error 'if "expected (if test then else); use when/unless for a single branch" s))
  (match els
    [(list _ test then else)
     (make-form-syntax 'if (stx-srcloc s) (stx-scopes s)
                       (list (expand-phase1 test ctx)
                             (expand-phase1 then ctx)
                             (expand-phase1 else ctx)))]))

(define (expand-begin s ctx)
  (define els (syntax-list-elements s))
  (unless els (raise-syntax-error 'begin "malformed begin" s))
  (define body (cdr els))
  (when (and (null? body)
             (not (memq (ectx-context ctx) '(module top))))
    (raise-syntax-error 'begin "empty begin is only allowed in a definition context" s))
  (make-form-syntax 'begin (stx-srcloc s) (stx-scopes s)
                    (for/list ([x (in-list body)]) (expand-phase1 x ctx))))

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

  (for ([id (in-list formals*)])
    (add-binding! (stx-scopes id) 'value (stx-e id)
                  (make-binding 'variable (next-local-key))
                  (ectx-phase ctx)))

  (define expanded-body (for/list ([b (in-list body*)]) (expand-phase1 b ctx)))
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
    [(binding? b) (raise-syntax-error 'set! "set! target is not a phase-1 variable" id)]
    [else (raise-syntax-error 'set! "set! target is not a variable" id)])
  (make-form-syntax 'set! (stx-srcloc s) (stx-scopes s)
                    (list id (expand-phase1 rhs ctx))))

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

(define (bind-definition! id ctx [kind 'variable] [override? #f])
  (define key (next-local-key))
  (add-binding! (stx-scopes id) 'value (stx-e id)
                (make-binding 'variable key)
                (ectx-phase ctx)
                override?)
  key)

(define (expand-define-values s ctx [override? #f])
  (unless (memq (ectx-context ctx) '(module top))
    (raise-syntax-error '#%define-values "definition is not in a definition context" s))
  (define-values (id rhs) (definition-head s ctx))
  (check-not-reserved-module-name! id)
  (bind-definition! id ctx 'variable override?)
  (define rhs* (expand-phase1 rhs ctx))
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
  (define rhs* (expand-phase1 rhs phase1-ctx))
  (define proc (evaluate-phase1 rhs* phase1-ctx))
  (for ([id (in-list idlist)])
    (add-binding! (stx-scopes id) 'macro (stx-e id)
                  (make-binding 'transformer proc)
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
                   (eq? (binding-payload (resolve-binding (car e) phase1-ctx 'value))
                        '#%define-values))
        (raise-syntax-error 'begin-for-syntax "body must contain only definitions" form))
      (define-values (id rhs) (definition-head h phase1-ctx))
      (list id rhs h)))
  (define keys
    (for/list ([d (in-list defs)])
      (bind-definition! (car d) phase1-ctx)))
  (define expanded-body
    (for/list ([d (in-list defs)] [key (in-list keys)])
      (match-define (list id rhs h) d)
      (define rhs* (expand-phase1 rhs phase1-ctx))
      (define v (evaluate-phase1 rhs* phase1-ctx))
      (define-phase1-variable! phase1-ctx key v)
      (make-form-syntax '#%define-values (stx-srcloc h) (stx-scopes h)
                        (list (make-syntax-list (list id) (stx-srcloc id) (stx-scopes id))
                              rhs*))))
  (make-form-syntax 'begin-for-syntax (stx-srcloc s) (stx-scopes s) expanded-body))

;; ---------------------------------------------------------------------------
;; phase-1 evaluation (delegated to eval.rkt to keep the expander independent)

(define-runtime-path eval-path "phase1-eval.rkt")
(define-runtime-path prim-path "phase1-prims.rkt")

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
