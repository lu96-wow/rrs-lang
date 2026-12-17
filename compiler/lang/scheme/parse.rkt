#lang racket/base

;; Scheme parse pass: expanded macro-module + declarations -> raw scheme-module.
;;
;; Names are resolved through the shared scope tables to printable keys.
;; Local formals are installed in fresh local scopes; the AST contains no scope
;; objects.

(provide parse-scheme-module)

(require racket/list
         "../../common/api.rkt"
         "../../common/diagnostic.rkt"
         "../../macro/model.rkt"
         "datum.rkt"
         "forms.rkt"
         "names.rkt"
         "errors.rkt")

(define (src-of s [fallback #f])
  (or (and (stx? s) (stx-srcloc s)) fallback))

(define (datum-of s) (if (stx? s) (stx->datum s) s))

(define (resolve-value world id)
  (resolve world id phase-runtime 'value (lambda (_p _s _n) #f)))

(define (lookup-decl decls key)
  (or (findf (lambda (d) (equal? key (scheme-fun-decl-key d)))
             (scheme-declarations-funs decls))
      (findf (lambda (d) (equal? key (scheme-global-decl-key d)))
             (scheme-declarations-globals decls))))

;; ---------------------------------------------------------------------------
;; parse context

(struct pctx (world [next-local #:mutable]) #:transparent)

(define (fresh-local-key! c name)
  (define id (pctx-next-local c))
  (set-pctx-next-local! c (add1 id))
  (list 'local-ref name id))

(define (install-local! c id)
  (define name (stx-e id))
  (define key (fresh-local-key! c name))
  (add-binding! (pctx-world c) (stx-scopes id) 'value name
                (make-binding 'variable (make-scheme-local-binding key))
                phase-runtime #f)
  key)

(define (quoted-immediate d src form)
  (cond
    [(boolean? d) d]
    [(exact-integer? d) d]
    [(or (eq? d 'nil) (null? d)) '()]
    [(and (pair? d) (eq? (car d) '#%utf8) (= 2 (length d))
          (symbol? (cadr d)))
     (define name (cadr d))
     (define ch
       (case name
         [(space) #\space]
         [(newline) #\newline]
         [(tab) #\tab]
         [else
          (define str (symbol->string name))
          (and (= 1 (string-length str)) (string-ref str 0))]))
     (if ch (list 'char ch)
         (scheme-fail 'scheme-parse
                      (format "unsupported quoted char: ~a" name)
                      (datum-of form) (src-of form)))]
    [else
     (scheme-fail 'scheme-parse
                  (format "quoted constant not supported in v1: ~a" d)
                  (datum-of form) src)]))

;; ---------------------------------------------------------------------------
;; expressions

(define (parse-body c forms parent-src)
  (define exprs (for/list ([f (in-list forms)]) (parse-expr c f parent-src)))
  (cond
    [(null? exprs)
     (scheme-fail 'scheme-parse "empty body" (map datum-of forms) parent-src)]
    [(null? (cdr exprs)) (car exprs)]
    [else (make-s-begin parent-src exprs)]))

(define (parse-lambda c s formals-stx body-stx src)
  (define world (pctx-world c))
  (define sc (new-scope world 'local))
  (define formals (syntax-list-elements formals-stx))
  (unless formals
    (scheme-fail 'scheme-parse
                 "lambda formals must be a proper identifier list"
                 (datum-of s) src))
  (define seen (make-hash))
  (define formal-stxs
    (for/list ([fm (in-list formals)])
      (unless (identifier? fm)
        (scheme-fail 'scheme-parse "lambda formal must be an identifier"
                     (datum-of fm) src))
      (define name (stx-e fm))
      (when (hash-has-key? seen name)
        (scheme-fail 'scheme-parse
                     (format "duplicate lambda formal: ~a" name)
                     (datum-of s) src))
      (hash-set! seen name #t)
      (add-scope-to-syntax fm sc)))
  (define body* (for/list ([b (in-list body-stx)])
                  (add-scope-to-syntax b sc)))
  (define formals-ast
    (for/list ([fm (in-list formal-stxs)])
      (define key (install-local! c fm))
      (make-scheme-formal key (stx-e fm))))
  (define body-ast (parse-body c body* src))
  (make-s-lambda src formals-ast body-ast))

(define (parse-arg-exprs c args src)
  (for/list ([a (in-list args)]) (parse-expr c a src)))

(define (parse-application c s rator-syn arg-syns src)
  ;; Resolve identifier operators directly when they name a module function or
  ;; a builtin primitive; other forms become dynamic applications (currently
  ;; limited to immediate lambda beta-reduction at lowering).
  (cond
    [(identifier? rator-syn)
     (define b (resolve-value (pctx-world c) rator-syn))
     (cond
       [(and (binding? b) (scheme-fun-binding? (binding-payload b)))
        (define payload (binding-payload b))
        (make-s-call src
                     (scheme-fun-binding-label payload)
                     (parse-arg-exprs c arg-syns src))]
       [(not (binding? b))
        (define name (stx-e rator-syn))
        (cond
          [(scheme-primitive? name)
           (define arity (scheme-primitive-arity name))
           (unless (= arity (length arg-syns))
             (scheme-fail 'scheme-parse
                          (format "~a expects ~a arguments, got ~a"
                                  name arity (length arg-syns))
                          (datum-of s) src))
           (make-s-prim src name (parse-arg-exprs c arg-syns src))]
          [else
           (define rator (parse-expr c rator-syn src))
           (make-s-app src rator (parse-arg-exprs c arg-syns src))])]
       [else
        ;; local/global binding in operator position: dynamic call later.
        (define rator (parse-expr c rator-syn src))
        (make-s-app src rator (parse-arg-exprs c arg-syns src))])]
    [(and (syntax-list-elements rator-syn)
          (eq? (syntax-head-symbol rator-syn) 'lambda))
     (define rator (parse-lambda c rator-syn
                                 (cadr (syntax-list-elements rator-syn))
                                 (cddr (syntax-list-elements rator-syn))
                                 src))
     (make-s-app src rator (parse-arg-exprs c arg-syns src))]
    [else
     (make-s-app src (parse-expr c rator-syn src)
                 (parse-arg-exprs c arg-syns src))]))

(define (parse-expr c s [parent-src #f])
  (define src (src-of s parent-src))
  (define v (stx-e s))
  (cond
    [(exact-integer? v) (make-s-lit src v)]
    [(boolean? v) (make-s-lit src v)]
    [(identifier? s)
     (define b (resolve-value (pctx-world c) s))
     (cond
       [(eq? b 'ambiguous)
        (scheme-fail 'scheme-parse
                     (format "ambiguous variable: ~a" (stx-e s))
                     (datum-of s) src)]
       [(binding? b)
        (define payload (binding-payload b))
        (cond
          [(scheme-local-binding? payload)
           (make-s-local src (scheme-local-binding-key payload))]
          [(scheme-global-binding? payload)
           (make-s-global src (scheme-global-binding-label payload))]
          [(scheme-fun-binding? payload)
           (scheme-fail 'scheme-parse
                        (format "function is not a first-class value yet: ~a"
                                (stx-e s))
                        (datum-of s) src)]
          [else
           (scheme-fail 'scheme-parse
                        (format "bad variable binding: ~a" (stx-e s))
                        (datum-of s) src)])]
       [(scheme-primitive? (stx-e s))
        (make-s-prim-ref src (stx-e s))]
       [else
        (scheme-fail 'scheme-parse
                     (format "unbound variable: ~a" (stx-e s))
                     (datum-of s) src)])]
    [(and (pair? v) (eq? (car v) '#%utf8))
     (make-s-lit src (quoted-immediate (datum-of s) src s))]
    ;; A list whose head is an unbound identifier may be a core form such as
    ;; `if`/`lambda`; user bindings shadow core names and go to application.
    [(and (pair? v) (identifier? (car v))
          (let ([head-binding (resolve-value (pctx-world c) (car v))])
            (not (binding? head-binding))))
     (parse-form c s src)]
    [(pair? v) (parse-list-expr c s src)]
    [else
     (scheme-fail 'scheme-parse
                  (format "unsupported expression: ~a" (datum-of s))
                  (datum-of s) src)]))

(define (parse-list-expr c s src)
  (define els (syntax-list-elements s))
  (unless (and els (pair? els))
    (scheme-fail 'scheme-parse "malformed application list" (datum-of s) src))
  (parse-application c s (car els) (cdr els) src))

(define (parse-form c s src)
  (define els (syntax-list-elements s))
  (define head (syntax-head-symbol s))
  (define (bad msg)
    (scheme-fail 'scheme-parse msg (datum-of s) src))
  (case head
    [(quote)
     (unless (and els (= (length els) 2))
       (bad "quote expects one datum"))
     (define d (stx->datum (cadr els)))
     (make-s-lit src (quoted-immediate d src s))]
    [(quote-syntax)
     (bad "quote-syntax is only valid at expansion time")]
    [(#%datum)
     (unless (and els (= (length els) 2))
       (bad "#%datum expects one datum"))
     (make-s-lit src (quoted-immediate (stx->datum (cadr els)) src s))]
    [(if)
     (unless (and els (= (length els) 4))
       (bad "if expects test then else"))
     (make-s-if src
                (parse-expr c (cadr els) src)
                (parse-expr c (caddr els) src)
                (parse-expr c (cadddr els) src))]
    [(begin)
     (make-s-begin src
                   (for/list ([f (in-list (cdr els))]) (parse-expr c f src)))]
    [(lambda)
     (unless (and els (>= (length els) 3))
       (bad "lambda expects formals and body"))
     (parse-lambda c s (cadr els) (cddr els) src)]
    [(set!)
     (unless (and els (= (length els) 3))
       (bad "set! expects target and rhs"))
     (define target (cadr els))
     (unless (identifier? target)
       (bad "set! target must be an identifier"))
     (define b (resolve-value (pctx-world c) target))
     (define rhs (parse-expr c (caddr els) src))
     (cond
       [(and (binding? b) (scheme-local-binding? (binding-payload b)))
        (make-s-set-local src
                          (scheme-local-binding-key (binding-payload b))
                          rhs)]
       [(and (binding? b) (scheme-global-binding? (binding-payload b)))
        (make-s-set-global src
                           (scheme-global-binding-label (binding-payload b))
                           rhs)]
       [else (bad (format "set! target is not a mutable variable: ~a"
                          (stx-e target)))])]
    [(#%app)
     (unless (and els (>= (length els) 3))
       (bad "#%app expects rator and operands"))
     (parse-application c s (cadr els) (cddr els) src)]
    [(%rt-call)
     ;; Internal compiler-managed scheme -> rt boundary call.
     ;; Surface shape: (%rt-call <rt-entry-identifier> arg ...)
     ;; Entry identifier `rt.demo/inc` names rt core label `(rt.demo inc)`.
     (unless (and els (>= (length els) 2) (identifier? (cadr els)))
       (bad "%rt-call expects an rt entry identifier and arguments"))
     (make-s-boundary src
                      (stx-e (cadr els))
                      (for/list ([a (in-list (cddr els))])
                        (parse-expr c a src)))]
    [(unquote unquote-splicing quasiquote)
     (bad (format "~a is not supported at runtime yet" head))]
    [else
     ;; Not a core form: ordinary application (including primitive names).
     (parse-list-expr c s src)]))

;; ---------------------------------------------------------------------------
;; module

(define (parse-scheme-module macro-module decls
                            #:scope-world [scope-world (make-scope-world)])
  (with-scheme-diagnostics
   (lambda ()
     (define path (macro-module-path macro-module))
     (define entries (effective-scheme-forms (macro-module-syntax macro-module)))
     (define c (pctx scope-world 0))
     (define funs-rev '())
     (define globals-rev '())
     (for ([entry (in-list entries)])
       (define f (car entry))
       (define es (syntax-list-elements f))
       (cond
         [(and es (memq (stx-e (car es)) '(require provide)))
          (void)]
         [(and es (eq? (stx-e (car es)) '#%define-values))
          (unless (= (length es) 3)
            (scheme-fail 'scheme-parse "malformed #%define-values"
                         (datum-of f) (src-of f)))
          (define ids (syntax-list-elements (cadr es)))
          (unless (and ids (= (length ids) 1) (identifier? (car ids)))
            (scheme-fail 'scheme-parse
                         "v1 supports one name per #%define-values"
                         (datum-of f) (src-of f)))
          (define name-id (car ids))
          (define name (stx-e name-id))
          (define key (scheme-module-key path name))
          (define rhs (caddr es))
          (define decl (lookup-decl decls key))
          (cond
            [(not decl)
             (scheme-fail 'scheme-parse
                          (format "missing declaration for module name: ~a" name)
                          (datum-of f) (src-of f))]
            [(scheme-fun-decl? decl)
             (define les (syntax-list-elements rhs))
             (unless (and les (eq? (stx-e (car les)) 'lambda)
                          (>= (length les) 3))
               (scheme-fail 'scheme-parse
                            "function declaration RHS must be lambda"
                            (datum-of rhs) (src-of rhs)))
             (define lam (parse-lambda c rhs (cadr les) (cddr les) (src-of rhs)))
             (define formals (s-lambda-formals lam))
             (unless (= (length formals) (scheme-fun-decl-arity decl))
               (scheme-fail 'scheme-parse
                            "lambda arity does not match declaration"
                            (datum-of rhs) (src-of rhs)))
             (set! funs-rev
                   (cons (make-scheme-fun (scheme-fun-decl-label decl)
                                          name formals
                                          (s-lambda-body lam)
                                          (src-of f))
                         funs-rev))]
            [(scheme-global-decl? decl)
             (define init (parse-expr c rhs (src-of f)))
             (set! globals-rev
                   (cons (make-scheme-global (scheme-global-decl-label decl)
                                             name init (src-of f))
                         globals-rev))])]
         [else
          (scheme-fail 'scheme-parse
                       (format "unsupported module-level form: ~a" (datum-of f))
                       (datum-of f) (src-of f))]))
     (values (make-scheme-module path
                                 (reverse funs-rev)
                                 (reverse globals-rev))
             '()))))
