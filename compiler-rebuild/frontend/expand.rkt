#lang racket/base

;; Generic macro expander and module walker.
;;
;; Phase 0 is language-neutral: it expands macros wherever they appear and
;; understands only the module protocol plus macro-definition forms.  Language
;; forms remain opaque syntax.

(provide (struct-out syntax-exn)
         make-ectx
         expand
         expand-head
         apply-transformer
         local-expand
         expand-module
         expand-phase1
         expand-generic
         resolve-binding
         resolve-head-binding
         current-expansion-context
         current-introduction-scopes
         flip-syntax-scope
         add-syntax-scope
         make-form-syntax
         make-syntax-list
         syntax-list-elements
         raise-syntax-error
         ;; re-export the syntax/scope surface used by consumers
         stx? stx-e stx-scopes stx-srcloc stx-props
         identifier? stx->datum stx->list
         stx-property stx-property-set stx-track-origin
         scope? new-scope new-interned-scope add-binding! resolve
         binding? binding-kind binding-payload binding-hname
         scope-set-add scope-set-remove scope-set-flip scope-set-member?
         empty-scope-set scope-set?)

(require racket/list
         racket/match
         "../common/api.rkt"
         "context.rkt"
         "error.rkt"
         "initial-env.rkt"
         "phase1-env.rkt"
         "phase1-eval.rkt"
         "phase1-prims.rkt"
         "syntax-pattern.rkt"
         "model.rkt"
         "spec.rkt")

;; ---------------------------------------------------------------------------
;; basic helpers

(define (next-local-key) (make-key 'local))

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

(define (transformer-binding? b)
  (and (binding? b) (eq? (binding-kind b) 'transformer)))

(define (variable-binding? b)
  (and (binding? b) (eq? (binding-kind b) 'variable)))

(define (core-form-binding? b)
  (and (binding? b) (eq? (binding-kind b) 'core-form)))

(define (transformer-procedure t)
  (if (and (pair? t) (procedure? (cdr t))) (cdr t) t))

;; ---------------------------------------------------------------------------
;; expansion entry

(define (expand s ctx)
  (if (= (ectx-phase ctx) 1)
      (expand-phase1 s ctx)
      (expand-generic s ctx)))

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
    [(require provide override layout-bind bind-rt-entry)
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

;; ---------------------------------------------------------------------------
;; module expansion

;; require-handler : (require-form, override? -> hash[local-name -> import])
;; import : (list hname transformer source-path)
(define (expand-module module-stx
                       [require-handler #f]
                       #:prelude-macros [prelude-macros (hash)]
                       #:macro-impls [macro-impls (make-hash)])
  (define els (syntax-list-elements module-stx))
  (unless (and els (>= (length els) 4))
    (raise-syntax-error 'module "expected (module path lang form ...)" module-stx))
  (match-define (list _ path-stx lang-stx body ...) els)
  (unless (symbol? (stx-e path-stx))
    (raise-syntax-error 'module "module path must be a symbol" path-stx))
  (unless (symbol? (stx-e lang-stx))
    (raise-syntax-error 'module "module language must be a symbol" lang-stx))
  (define path (stx-e path-stx))
  (define lang (stx-e lang-stx))

  ;; The prelude scope must be allocated before the module scope so that the
  ;; module scope is the newest scope and therefore the binding-table attach
  ;; point.
  (define prelude-scope
    (and (hash? prelude-macros)
         (positive? (hash-count prelude-macros))
         (new-scope 'prelude)))
  (define module-scope (new-scope 'module))
  (define module-scopes
    (if prelude-scope
        (scope-set-add (scope-set-add empty-scope-set prelude-scope) module-scope)
        (scope-set-add empty-scope-set module-scope)))

  (define body*
    (for/list ([f (in-list body)])
      (define f* (if prelude-scope (add-syntax-scope f prelude-scope) f))
      (add-syntax-scope f* module-scope)))

  (define base-stx (stx '|base| module-scopes #f (hash)))
  (define mectx (make-ectx (make-initial-env)
                           #:context 'module
                           #:phase1-env (make-phase1-frame)))

  (define syntax-rev '())
  (define imports-rev '())
  (define export-requests-rev '())
  (define protocol-rev '())
  (define local-macros (make-hash))       ; hname -> binding-entry
  (define imported-macros (make-hash))    ; local-name -> (list binding-entry source-path)
  (define defined-table (make-hash))      ; defined-sym -> id

  (when prelude-scope
    (for ([(name t) (in-hash prelude-macros)])
      (define hn (hname 'macro (list 'prelude name) name))
      (add-binding! (scope-set-add empty-scope-set prelude-scope)
                    'macro name
                    (make-binding 'transformer t hn))))

  (define (local-macro-hname id)
    (make-module-hname 'macro path 1
                       (choose-defined-sym id base-stx defined-table)
                       (stx-e id)))

  (define (install-macro! local-name hname transformer source-path override?)
    (add-binding! module-scopes 'macro local-name
                  (make-binding 'transformer (cons hname transformer) hname)
                  0 override?)
    (hash-set! macro-impls hname transformer)
    (define entry (binding-entry local-name hname (macro-type 1)
                                 (if source-path
                                     (imported-origin hname)
                                     (defined-origin))))
    (if source-path
        (hash-set! imported-macros local-name (list entry source-path))
        (hash-set! local-macros hname entry)))

  (define (install-require! req-form override?)
    (unless require-handler
      (raise-syntax-error 'require "no require handler in this expansion" req-form))
    (define imports (require-handler req-form override?))
    (unless (hash? imports)
      (raise-syntax-error 'require "require handler must return a macro table" req-form))
    (for ([(name import) (in-hash imports)])
      (match-define (list hname transformer source-path) import)
      (install-macro! name hname transformer source-path override?)))

  (define (syntax-origin f)
    (if (stx-property f 'origin) 'macro 'source))

  (define (record-import-request! req-form override?)
    (define datas (stx->datum req-form))
    (unless (and (pair? datas) (eq? (car datas) 'require))
      (raise-syntax-error 'require "expected a require form" req-form))
    (for ([spec-datum (in-list (cdr datas))])
      (define spec (parse-require-spec spec-datum))
      (set! imports-rev
            (cons (import-request spec
                                  (require-spec-paths spec)
                                  (require-spec-spaces spec)
                                  (syntax-origin req-form)
                                  override?)
                  imports-rev))))

  (define (record-export-request! form override?)
    (set! export-requests-rev
          (cons (export-request (parse-provide-form form)
                                (syntax-origin form) override?)
                export-requests-rev)))

  (define (emit-protocol! kind form override?)
    (define e (syntax-list-elements form))
    (unless e (raise-syntax-error kind "malformed protocol form" form))
    (case kind
      [(layout-bind)
       (unless (= (length e) 3)
         (raise-syntax-error 'layout-bind "expected (layout-bind id symbol)" form))
       (unless (symbol? (stx-e (caddr e)))
         (raise-syntax-error 'layout-bind "layout symbol must be a symbol" form))
       (set! protocol-rev
             (cons (protocol-request 'layout-bind (cadr e) (stx-e (caddr e)) override?)
                   protocol-rev))]
      [(bind-rt-entry)
       (unless (= (length e) 2)
         (raise-syntax-error 'bind-rt-entry "expected (bind-rt-entry id)" form))
       (set! protocol-rev
             (cons (protocol-request 'bind-rt-entry (cadr e) #f override?)
                   protocol-rev))]))

  (define (expand-define-values! h override?)
    (define e (syntax-list-elements h))
    (unless (and e (= (length e) 3))
      (raise-syntax-error '#%define-values
                          "expected (#%define-values (id ...) rhs)" h))
    (define ids (syntax-list-elements (cadr e)))
    (unless (and ids (andmap identifier? ids))
      (raise-syntax-error '#%define-values "expected a list of identifiers" h))
    ;; letrec: bind all names before expanding the RHS.
    (for ([id (in-list ids)])
      (define hn
        (make-module-hname 'value path 0
                           (choose-defined-sym id base-stx defined-table)
                           (stx-e id)))
      (add-binding! (stx-scopes id) 'value (stx-e id)
                    (make-binding 'variable (hname-id hn) hn)
                    0 override?))
    (define rhs* (expand-generic (caddr e) mectx))
    (set! syntax-rev
          (cons (make-form-syntax '#%define-values (stx-srcloc h) (stx-scopes h)
                                  (list (make-syntax-list ids
                                                          (stx-srcloc (cadr e))
                                                          (stx-scopes (cadr e)))
                                        rhs*))
                syntax-rev)))

  (define (expand-define-syntaxes! h override?)
    (define e (syntax-list-elements h))
    (unless (and e (= (length e) 3))
      (raise-syntax-error '#%define-syntaxes
                          "expected (#%define-syntaxes (id ...) rhs)" h))
    (define ids (syntax-list-elements (cadr e)))
    (unless (and ids (andmap identifier? ids))
      (raise-syntax-error '#%define-syntaxes "expected a list of identifiers" h))
    (define rhs (caddr e))
    (define phase1-ctx (struct-copy ectx mectx [phase 1]))
    (define rhs* (expand-phase1 rhs phase1-ctx))
    (define proc (evaluate-phase1 rhs* phase1-ctx))
    (for ([id (in-list ids)])
      (define hn (local-macro-hname id))
      (define name (stx-e id))
      (add-binding! (stx-scopes id) 'macro name
                    (make-binding 'transformer (cons hn proc) hn)
                    0 override?)
      (hash-set! macro-impls hn proc)
      (hash-set! local-macros hn
                 (binding-entry name hn (macro-type 1) (defined-origin)))))

  (define (expand-begin-for-syntax! h)
    (define els (syntax-list-elements h))
    (unless els (raise-syntax-error 'begin-for-syntax "malformed" h))
    (define phase1-ctx (struct-copy ectx mectx [phase 1]))
    (define defs
      (for/list ([form (in-list (cdr els))])
        (define hd (expand-head form phase1-ctx))
        (define fe (syntax-list-elements hd))
        (unless (and fe (eq? (stx-e (car fe)) '#%define-values))
          (raise-syntax-error 'begin-for-syntax
                              "body must contain only definitions" form))
        hd))
    ;; letrec: install all phase-1 variable bindings before evaluating any RHS.
    (define entries
      (for/list ([def (in-list defs)])
        (define fe (syntax-list-elements def))
        (define ids (syntax-list-elements (cadr fe)))
        (unless (and ids (= (length ids) 1) (identifier? (car ids)))
          (raise-syntax-error 'begin-for-syntax
                              "only single definitions are supported" def))
        (define id (car ids))
        (define key (make-key (stx-e id)))
        (add-binding! (stx-scopes id) 'value (stx-e id)
                      (make-binding 'variable key) 1)
        (list id key (caddr fe))))
    (for ([entry (in-list entries)])
      (define id (car entry))
      (define key (cadr entry))
      (define rhs-form (caddr entry))
      (define rhs* (expand-phase1 rhs-form phase1-ctx))
      (define v (evaluate-phase1 rhs* phase1-ctx))
      (eval-frame-define! (ectx-phase1-env phase1-ctx) key v)))

  (define (wrap-language-override h)
    (make-form-syntax 'override (stx-srcloc h) (stx-scopes h)
                      (list (expand-generic h mectx))))

  (define (handle-override! h)
    (define e (syntax-list-elements h))
    (unless (and e (= (length e) 2))
      (raise-syntax-error 'override "expected (override form)" h))
    (define inner (expand-head (cadr e) mectx))
    (define ie (syntax-list-elements inner))
    (define head (and ie (identifier? (car ie)) (stx-e (car ie))))
    (case head
      [(#%define-values) (expand-define-values! inner #t)]
      [(#%define-syntaxes) (expand-define-syntaxes! inner #t)]
      [(require)
       (record-import-request! inner #t)
       (install-require! inner #t)]
      [(provide) (record-export-request! inner #t)]
      [(layout-bind) (emit-protocol! 'layout-bind inner #t)]
      [(bind-rt-entry) (emit-protocol! 'bind-rt-entry inner #t)]
      [(begin)
       (for ([f (in-list (cdr ie))]) (walk! f #t))]
      [else
       (set! syntax-rev (cons (wrap-language-override inner) syntax-rev))]))

  (define (walk! f [override? #f])
    (define h (expand-head f mectx))
    (define e (syntax-list-elements h))
    (define head (and e (identifier? (car e)) (stx-e (car e))))
    (case head
      [(begin)
       (for ([x (in-list (cdr e))]) (walk! x override?))]
      [(override) (handle-override! h)]
      [(require)
       (record-import-request! h override?)
       (install-require! h override?)]
      [(provide) (record-export-request! h override?)]
      [(layout-bind) (emit-protocol! 'layout-bind h override?)]
      [(bind-rt-entry) (emit-protocol! 'bind-rt-entry h override?)]
      [(#%define-values) (expand-define-values! h override?)]
      [(#%define-syntaxes) (expand-define-syntaxes! h override?)]
      [(begin-for-syntax) (expand-begin-for-syntax! h)]
      [else
       (if override?
           (set! syntax-rev (cons (wrap-language-override h) syntax-rev))
           (set! syntax-rev (cons (expand-generic h mectx) syntax-rev)))]))

  (for ([f (in-list body*)]) (walk! f))

  ;; Resolve macro exports.  Value/type/label exports are filled by the
  ;; language consumer.
  (define exports (empty-namespace))
  (define current-provide-override? (make-parameter #f))
  (define (put-entry! entry)
    (define name (binding-entry-name entry))
    (define old (hash-ref (namespace-macro exports) name #f))
    (when (and old
               (not (hname=? (binding-entry-id old) (binding-entry-id entry)))
               (not (current-provide-override?)))
      (raise-syntax-error 'provide
                          (format "conflicting macro exports for ~a" name)
                          module-stx))
    (namespace-add exports 'macro name entry))

  (define (materialize-provide spec)
    (cond
      [(provide-name? spec)
       (define space (provide-name-space spec))
       (define id (provide-name-id spec))
       (cond
         [(not (or (not space) (eq? space 'macro))) '()]
         [else
          (define resolved
            (cond
              [(identifier? id)
               (define b (resolve id 0 'macro (lambda (_p _s _n) #f)))
               (cond
                 [(eq? b 'ambiguous)
                  (raise-syntax-error 'provide "ambiguous macro export" id)]
                 [(and (binding? b) (eq? (binding-kind b) 'transformer))
                  (binding-hname b)]
                 [else #f])]
              [else #f]))
          (cond
            [(not resolved)
             (when (eq? space 'macro)
               (raise-syntax-error 'provide "not a macro" id))
             '()]
            [else
             (define name (if (identifier? id) (stx-e id) id))
             (define local? (hash-ref local-macros resolved #f))
             (list (binding-entry name resolved (macro-type 1)
                                  (if local?
                                      (defined-origin)
                                      (imported-origin resolved))))])])]
      [(provide-all-defined? spec)
       (sort (hash-values local-macros) symbol<? #:key binding-entry-name)]
      [(provide-all-from? spec)
       (define wanted (provide-all-from-paths spec))
       (define (wanted-source? source)
         (or (null? wanted)
             (ormap (lambda (p) (equal? p source)) wanted)
             (ormap (lambda (p) (equal? p (list source))) wanted)))
       (for/list ([pair (in-list (sort (hash-values imported-macros)
                                       symbol<? #:key (lambda (p) (binding-entry-name (car p)))))]
                  #:when (wanted-source? (cadr pair)))
         (car pair))]
      [(provide-rename? spec)
       (append*
        (for/list ([pair (in-list (provide-rename-pairs spec))])
          (define old-spec (car pair))
          (define new-id (cadr pair))
          (define new-name (stx-e new-id))
          (for/list ([e (in-list (materialize-provide old-spec))])
            (binding-entry new-name (binding-entry-id e)
                           (binding-entry-type e) (binding-entry-origin e)))))]
      [(provide-prefix? spec)
       (append*
        (for/list ([sub (in-list (provide-prefix-specs spec))])
          (for/list ([e (in-list (materialize-provide sub))])
            (define new-name
              (string->symbol
               (format "~a~a" (provide-prefix-prefix spec)
                       (binding-entry-name e))))
            (binding-entry new-name (binding-entry-id e)
                           (binding-entry-type e) (binding-entry-origin e)))))]
      [(provide-except? spec)
       (define drop (provide-except-names spec))
       (for/list ([e (in-list (materialize-provide (provide-except-inner spec)))]
                  #:unless (memq (binding-entry-name e) drop))
         e)]
      [else '()]))

  (for ([er (in-list (reverse export-requests-rev))])
    (parameterize ([current-provide-override? (export-request-override? er)])
      (for ([spec (in-list (export-request-spec er))])
        (for ([entry (in-list (materialize-provide spec))])
          (put-entry! entry)))))

  (module path lang module-scopes
          (reverse syntax-rev)
          (reverse imports-rev)
          (reverse export-requests-rev)
          exports
          (reverse protocol-rev)
          module-stx))

;; ---------------------------------------------------------------------------
;; phase-1 expansion

(define (evaluate-phase1 stx ctx)
  (define frame (or (ectx-phase1-env ctx) (make-phase1-frame)))
  (eval-for-syntax stx ctx frame (make-phase1-primitives)))

(define (expand-phase1 s ctx [fuel 10000])
  (when (zero? fuel)
    (raise-syntax-error 'expand "phase-1 macro expansion does not terminate" s))
  (define e (stx-e s))
  (cond
    [(symbol? e) (expand-phase1-identifier s ctx fuel)]
    [(and (pair? e) (identifier? (car e))) (expand-phase1-form s ctx fuel)]
    [(or (pair? e) (null? e)) (expand-phase1-implicit '#%app s ctx)]
    [else (expand-phase1-implicit '#%datum s ctx)]))

(define (expand-phase1-identifier s ctx [fuel 10000])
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
    [else s]))

(define (expand-phase1-form s ctx [fuel 10000])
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
     (if (ectx-only-immediate? ctx) out (expand-phase1 out (phase1-expression-ctx ctx) (sub1 fuel)))]
    [else (expand-phase1-implicit '#%app s ctx)]))

(define (expand-phase1-core tag s ctx)
  (case tag
    [(module) (raise-syntax-error 'module "nested modules are not supported" s)]
    [(#%define-values) (expand-phase1-define-values s ctx)]
    [(#%letrec-values)
     (raise-syntax-error '#%letrec-values "internal form is not allowed in source" s)]
    [(#%app) (expand-phase1-app s ctx)]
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
    [(if) (expand-phase1-if s ctx)]
    [(begin) (expand-phase1-begin s ctx)]
    [(lambda) (expand-phase1-lambda s ctx)]
    [(set!) (expand-phase1-set! s ctx)]
    [(syntax-rules) s]
    [else (raise-syntax-error 'expand (format "unknown core form: ~a" tag) s)]))

(define (require-arity who s n)
  (define els (syntax-list-elements s))
  (unless (and els (= (length els) n))
    (raise-syntax-error who (format "expected ~a elements" n) s))
  els)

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
          (define hid (stx '#%datum (stx-scopes s) (stx-srcloc s) (hash)))
          (stx (cons hid s) (stx-scopes s) (stx-srcloc s) (stx-props s))]
         [(#%top)
          (define hid (stx '#%top (stx-scopes s) (stx-srcloc s) (hash)))
          (stx (cons hid s) (stx-scopes s) (stx-srcloc s) (stx-props s))]))
     (expand-phase1 form ctx)]))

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
       (struct-copy stx x
                    [e e*]
                    [scopes (scope-set-add (stx-scopes x) sc)])]))
  (walk s))

(define (phase1-expression-ctx ctx)
  (if (eq? (ectx-context ctx) 'expression)
      ctx
      (struct-copy ectx ctx [context 'expression])))

(define (expand-phase1-app s ctx)
  (define els (syntax-list-elements s))
  (unless (and els (pair? els))
    (raise-syntax-error '#%app "malformed application" s))
  (define expr-ctx (phase1-expression-ctx ctx))
  (make-form-syntax '#%app (stx-srcloc s) (stx-scopes s)
                    (for/list ([x (in-list (cdr els))])
                      (expand-phase1 x expr-ctx))))

(define (expand-phase1-if s ctx)
  (define els (syntax-list-elements s))
  (unless (and els (= (length els) 4))
    (raise-syntax-error 'if "expected (if test then else)" s))
  (define expr-ctx (phase1-expression-ctx ctx))
  (make-form-syntax 'if (stx-srcloc s) (stx-scopes s)
                    (for/list ([x (in-list (cdr els))])
                      (expand-phase1 x expr-ctx))))

(define (expand-phase1-begin s ctx)
  (define els (syntax-list-elements s))
  (unless els (raise-syntax-error 'begin "malformed begin" s))
  (define body (cdr els))
  (when (and (null? body)
             (not (memq (ectx-context ctx) '(module top))))
    (raise-syntax-error 'begin "empty begin is only allowed in a definition context" s))
  (define expr-ctx (phase1-expression-ctx ctx))
  (make-form-syntax 'begin (stx-srcloc s) (stx-scopes s)
                    (for/list ([x (in-list body)]) (expand-phase1 x expr-ctx))))

(define (expand-phase1-lambda s ctx)
  (define els (syntax-list-elements s))
  (unless (and els (>= (length els) 3))
    (raise-syntax-error 'lambda "expected (lambda (id ...) body ...)" s))
  (define formals (syntax-list-elements (cadr els)))
  (unless (and formals (andmap identifier? formals))
    (raise-syntax-error 'lambda "lambda formals must be identifiers" s))
  (define names (map stx-e formals))
  (unless (= (length names) (length (remove-duplicates names)))
    (raise-syntax-error 'lambda "duplicate lambda formal" s))
  (define local-scope (new-scope 'local))
  (define formals*
    (for/list ([id (in-list formals)]) (add-syntax-scope id local-scope)))
  (define body*
    (for/list ([b (in-list (cddr els))]) (add-syntax-scope b local-scope)))
  (for ([id (in-list formals*)])
    (add-binding! (stx-scopes id) 'value (stx-e id)
                  (make-binding 'variable (make-key (stx-e id)))
                  1))
  (define body-expanded (expand-phase1-body body* ctx))
  (make-form-syntax 'lambda (stx-srcloc s) (stx-scopes s)
                    (cons (make-syntax-list formals* (stx-srcloc (cadr els))
                                            (stx-scopes (cadr els)))
                          body-expanded)))

;; Expand a phase-1 body with internal definitions.  This follows the shape of
;; Racket's expand-body: add an inside-edge scope, partially expand to discover
;; definitions, install their bindings, then rewrite to #%letrec-values.
(define (expand-phase1-body forms ctx)
  (define body-scope (new-scope 'local))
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
                             "phase-1 internal definitions support one identifier"
                             h))
       (define id (car ids))
       (add-binding! (stx-scopes id) 'value (stx-e id)
                     (make-binding 'variable (make-key (stx-e id)))
                     1)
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
      (add-body-scope (expand-phase1 e expr-ctx) body-scope)))
  (cond
    [(null? clauses) expanded-exprs]
    [else
     (define expanded-clauses
       (for/list ([cl (in-list clauses)])
         (define id (car cl))
         (define rhs (cadr cl))
         (make-syntax-list
          (list (make-syntax-list (list id) (stx-srcloc id) (stx-scopes id))
                (add-body-scope (expand-phase1 rhs expr-ctx) body-scope))
          (stx-srcloc id) (stx-scopes id))))
     (define loc (stx-srcloc (car forms*)))
     (define scopes (stx-scopes (car forms*)))
     (list (make-form-syntax '#%letrec-values loc scopes
                             (cons (make-syntax-list expanded-clauses loc scopes)
                                   expanded-exprs)))]))

(define (expand-phase1-set! s ctx)
  (define els (require-arity 'set! s 3))
  (match-define (list _ id rhs) els)
  (unless (identifier? id)
    (raise-syntax-error 'set! "set! target must be an identifier" s))
  (define b (resolve-binding id ctx 'value))
  (cond
    [(eq? b 'ambiguous) (raise-syntax-error 'set! "ambiguous set! target" s)]
    [(not b) (raise-syntax-error 'set! "set! target is unbound" id)]
    [(variable-binding? b) (void)]
    [else (raise-syntax-error 'set! "set! target is not a phase-1 variable" id)])
  (make-form-syntax 'set! (stx-srcloc s) (stx-scopes s)
                    (list id (expand-phase1 rhs (phase1-expression-ctx ctx)))))

(define (expand-phase1-define-values s ctx)
  (unless (memq (ectx-context ctx) '(module top))
    (raise-syntax-error '#%define-values "definition is not in a definition context" s))
  (define els (require-arity '#%define-values s 3))
  (define ids (syntax-list-elements (cadr els)))
  (unless (and ids (= (length ids) 1) (identifier? (car ids)))
    (raise-syntax-error '#%define-values "only single definitions are supported" s))
  (define id (car ids))
  (add-binding! (stx-scopes id) 'value (stx-e id)
                (make-binding 'variable (make-key (stx-e id)))
                1)
  (make-form-syntax '#%define-values (stx-srcloc s) (stx-scopes s)
                    (list (make-syntax-list (list id) (stx-srcloc id) (stx-scopes id))
                          (expand-phase1 (caddr els) (phase1-expression-ctx ctx)))))
