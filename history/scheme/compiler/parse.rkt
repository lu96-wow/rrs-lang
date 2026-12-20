#lang racket/base

;; Scheme parse pass: expanded macro-module + declarations -> raw scheme-module.
;;
;; Names are resolved through the shared scope tables to printable keys.
;; Local formals are installed in fresh local scopes; the AST contains no scope
;; objects.

(provide parse-scheme-module)

(require racket/list
         "../../rt/compiler/common/api.rkt"
         "../../rt/compiler/common/diagnostic.rkt"
         "../../rt/compiler/macro/model.rkt"
         "datum.rkt"
         "forms.rkt"
         "names.rkt"
         "prim-wrappers.rkt"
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

(define (lookup-type-decl decls key)
  (findf (lambda (d) (and (scheme-record-decl? d)
                          (equal? key (scheme-record-decl-key d))))
         (scheme-declarations-types decls)))

;; ---------------------------------------------------------------------------
;; parse context

(struct pctx (world path [next-local #:mutable] [next-const #:mutable])
  #:transparent)

(define (fresh-local-key! c name)
  (define id (pctx-next-local c))
  (set-pctx-next-local! c (add1 id))
  (list 'local-ref name id))

(define (fresh-const-id! c)
  (define id (pctx-next-const c))
  (set-pctx-next-const! c (add1 id))
  id)

(define (install-local! c id)
  (define name (stx-e id))
  (define key (fresh-local-key! c name))
  (add-binding! (pctx-world c) (stx-scopes id) 'value name
                (make-binding 'variable (make-scheme-local-binding key))
                phase-runtime #f)
  key)

(define (resolve-char-spec d src form)
  (unless (and (pair? d) (eq? (car d) '#%utf8) (= 2 (length d))
               (symbol? (cadr d)))
    (scheme-fail 'scheme-parse "malformed character literal"
                 (datum-of form) src))
  (define name (cadr d))
  (case name
    [(space) #\space]
    [(newline) #\newline]
    [(tab) #\tab]
    [else
     (define str (symbol->string name))
     (or (and (= 1 (string-length str)) (string-ref str 0))
         (scheme-fail 'scheme-parse
                      (format "unsupported char literal: ~a" name)
                      (datum-of form) src))]))

(define (parse-byte-payload bs src form)
  (for/list ([b (in-list bs)])
    (unless (and (exact-integer? b) (<= 0 b 255))
      (scheme-fail 'scheme-parse
                   "byte literal element must be an exact integer in 0..255"
                   (datum-of form) src))
    b))

(define (literal-form-head d)
  (and (pair? d) (memq (car d) '(#%utf8 #%string #%bytes #%vector))
       (car d)))

(define (datum->constant-descriptor d src form)
  (define head (literal-form-head d))
  (cond
    [(boolean? d) (list 'boolean d)]
    [(exact-integer? d) (list 'integer d)]
    [(null? d) (list 'null)]
    [(symbol? d) (list 'symbol (symbol->string d))]
    [(eq? head '#%utf8)
     (list 'char (char->integer (resolve-char-spec d src form)))]
    [(eq? head '#%string)
     (define bs (parse-byte-payload (cdr d) src form))
     (define str
       (with-handlers ([exn:fail?
                        (lambda (_e)
                          (scheme-fail 'scheme-parse
                                       "invalid UTF-8 string literal"
                                       (datum-of form) src))])
         (bytes->string/utf-8 (list->bytes bs))))
     (list 'string str)]
    [(eq? head '#%bytes)
     (cons 'bytes (parse-byte-payload (cdr d) src form))]
    [(eq? head '#%vector)
     (unless (list? (cdr d))
       (scheme-fail 'scheme-parse "malformed vector literal"
                    (datum-of form) src))
     (cons 'vector
           (for/list ([e (in-list (cdr d))])
             (datum->constant-descriptor e src form)))]
    [(pair? d)
     (list 'pair
           (datum->constant-descriptor (car d) src form)
           (datum->constant-descriptor (cdr d) src form))]
    [else
     (scheme-fail 'scheme-parse
                  (format "unsupported literal datum: ~a" d)
                  (datum-of form) src)]))

(define (quoted-constant c d src form)
  (cond
    [(boolean? d) (make-s-lit src d)]
    [(exact-integer? d) (make-s-lit src d)]
    [(null? d) (make-s-lit src '())]
    [(eq? (literal-form-head d) '#%utf8)
     (make-s-lit src (list 'char (resolve-char-spec d src form)))]
    [else
     (make-s-const src (fresh-const-id! c)
                   (datum->constant-descriptor d src form))]))

;; ---------------------------------------------------------------------------
;; expressions

(define (parse-body c forms parent-src)
  (define exprs (for/list ([f (in-list forms)]) (parse-expr c f parent-src)))
  (cond
    [(null? exprs)
     (scheme-fail 'scheme-parse "empty body" (map datum-of forms) parent-src)]
    [(null? (cdr exprs)) (car exprs)]
    [else (make-s-begin parent-src exprs)]))

(define (parse-formals-syntax formals-stx allow-rest? who s src)
  ;; Returns (values required-formal-stxs rest-formal-stx-or-#f).
  ;; Proper lists are fixed arity; dotted/bare tails are rest formals when
  ;; `allow-rest?` is true (ordinary lambda/case-lambda clauses), or an error
  ;; for fixed-only declaration positions.
  (let loop ([x formals-stx] [rev '()])
    (cond
      [(syntax-end? x) (values (reverse rev) #f)]
      [(syntax-pair? x)
       (loop (syntax-cdr x) (cons (syntax-car x) rev))]
      [(identifier? x)
       (if allow-rest?
           (values (reverse rev) x)
           (scheme-fail 'scheme-parse
                        "lambda formals must be a proper identifier list"
                        (datum-of s) src))]
      [else
       (scheme-fail 'scheme-parse
                    (if allow-rest?
                        (format "~a formals must be a proper identifier list or rest identifier"
                                who)
                        "lambda formals must be a proper identifier list")
                    (datum-of s) src)])))

(define (parse-lambda c s formals-stx body-stx src
                      #:allow-rest? [allow-rest? #f]
                      #:who [who 'lambda])
  (define world (pctx-world c))
  (define sc (new-scope world 'local))
  (define-values (formals rest-formal)
    (parse-formals-syntax formals-stx allow-rest? who s src))
  (define seen (make-hash))
  (define (check/scope-formal! fm)
    (unless (identifier? fm)
      (scheme-fail 'scheme-parse "lambda formal must be an identifier"
                   (datum-of fm) src))
    (define name (stx-e fm))
    (when (hash-has-key? seen name)
      (scheme-fail 'scheme-parse
                   (format "duplicate lambda formal: ~a" name)
                   (datum-of s) src))
    (hash-set! seen name #t)
    (add-scope-to-syntax fm sc))
  (define formal-stxs
    (for/list ([fm (in-list formals)]) (check/scope-formal! fm)))
  (define rest-formal-stx
    (and rest-formal (check/scope-formal! rest-formal)))
  (define body* (for/list ([b (in-list body-stx)])
                  (add-scope-to-syntax b sc)))
  (define formals-ast
    (for/list ([fm (in-list formal-stxs)])
      (define key (install-local! c fm))
      (make-scheme-formal key (stx-e fm))))
  (define rest-formal-ast
    (and rest-formal-stx
         (let ([key (install-local! c rest-formal-stx)])
           (make-scheme-formal key (stx-e rest-formal-stx)))))
  (define body-ast (parse-body c body* src))
  (make-s-lambda src formals-ast rest-formal-ast body-ast))

(define (parse-arg-exprs c args src)
  (for/list ([a (in-list args)]) (parse-expr c a src)))

(define (parse-application c s rator-syn arg-syns src)
  ;; Resolve identifier operators directly when they name a module function or
  ;; a builtin primitive; other forms become dynamic applications.  Only a
  ;; fixed-arity immediate `lambda` is beta-reduced by lowering; rest lambdas
  ;; and case-lambda allocate a closure and go through dynamic `app`.
  (cond
    [(identifier? rator-syn)
     (define b (resolve-value (pctx-world c) rator-syn))
     (cond
       [(and (binding? b) (scheme-boundary-binding? (binding-payload b)))
        (define payload (binding-payload b))
        (make-s-boundary src
                         (scheme-boundary-binding-entry payload)
                         (parse-arg-exprs c arg-syns src))]
       [(and (binding? b) (scheme-fun-binding? (binding-payload b)))
        (define payload (binding-payload b))
        (make-s-call src
                     (scheme-fun-binding-label payload)
                     (parse-arg-exprs c arg-syns src))]
       [(not (binding? b))
        (define name (stx-e rator-syn))
        (cond
          [(scheme-primitive? name)
           (unless (scheme-primitive-arity-ok? name (length arg-syns))
             (scheme-fail 'scheme-parse
                          (format "~a expects ~a arguments, got ~a"
                                  name
                                  (scheme-primitive-arity-label name)
                                  (length arg-syns))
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
                                 src #:allow-rest? #t))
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
           (make-s-fun-ref src (scheme-fun-binding-label payload))]
          [(scheme-boundary-binding? payload)
           (scheme-fail 'scheme-parse
                        (format "boundary function can only be called directly: ~a"
                                (stx-e s))
                        (datum-of s) src)]
          [else
           (scheme-fail 'scheme-parse
                        (format "bad variable binding: ~a" (stx-e s))
                        (datum-of s) src)])]
       [(eq? (stx-e s) 'most-positive-fixnum)
        (make-s-lit src (- (expt 2 60) 1))]
       [(eq? (stx-e s) 'most-negative-fixnum)
        (make-s-lit src (- (expt 2 60)))]
       [(scheme-primitive? (stx-e s))
        (make-s-prim-ref src (stx-e s)
                           (scheme-prim-value-label (pctx-path c) (stx-e s)))]
       [else
        (scheme-fail 'scheme-parse
                     (format "unbound variable: ~a" (stx-e s))
                     (datum-of s) src)])]
    [(and (pair? v) (identifier? (car v))
          (memq (stx-e (car v)) '(#%utf8 #%string #%bytes #%vector)))
     (quoted-constant c (datum-of s) src s)]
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

;; ---------------------------------------------------------------------------
;; quasiquote

(define (split-syntax-template s)
  (let loop ([x s] [rev '()])
    (cond
      [(syntax-end? x) (values (reverse rev) #f)]
      [(syntax-pair? x) (loop (syntax-cdr x) (cons (syntax-car x) rev))]
      [else (values (reverse rev) x)])))

(define (qq-null-ast src) (make-s-lit src '()))

(define (qq-symbol-ast c sym src form)
  (quoted-constant c sym src form))

(define (qq-cons-ast src car-ast cdr-ast)
  (make-s-prim src 'cons (list car-ast cdr-ast)))

(define (qq-unquote-arg s sym)
  (define els (syntax-list-elements s))
  (and els
       (pair? els)
       (identifier? (car els))
       (eq? (stx-e (car els)) sym)
       (= (length els) 2)
       (cadr els)))

(define (qq-fold-elements c elems tail-ast depth src)
  (for/fold ([acc tail-ast])
            ([el (in-list (reverse elems))])
    (define splice-arg
      (and (= depth 1) (qq-unquote-arg el 'unquote-splicing)))
    (if splice-arg
        (make-s-prim src '%append2
                     (list (parse-expr c splice-arg src) acc))
        (qq-cons-ast src
                     (parse-quasiquote-template c el depth src)
                     acc))))

(define (parse-quasiquote-template c s depth src)
  (cond
    [(not (syntax-pair? s))
     (if (syntax-end? s)
         (qq-null-ast src)
         (quoted-constant c (stx->datum s) src s))]
    [else
     (define-values (elems tail) (split-syntax-template s))
     (cond
       [(and (not tail) (pair? elems))
     (define head (car elems))
     (define head-sym (and (identifier? head) (stx-e head)))
     (cond
       [(and (eq? head-sym 'unquote) (= (length elems) 2))
        (if (= depth 1)
            (parse-expr c (cadr elems) src)
            (qq-cons-ast
             src
             (qq-symbol-ast c 'unquote src s)
             (qq-cons-ast src
                          (parse-quasiquote-template
                           c (cadr elems) (sub1 depth) src)
                          (qq-null-ast src))))]
       [(and (eq? head-sym 'unquote-splicing) (= (length elems) 2))
        (if (= depth 1)
            (scheme-fail 'scheme-parse
                         "unquote-splicing is only valid in a list or vector"
                         (datum-of s) src)
            (qq-cons-ast
             src
             (qq-symbol-ast c 'unquote-splicing src s)
             (qq-cons-ast src
                          (parse-quasiquote-template
                           c (cadr elems) (sub1 depth) src)
                          (qq-null-ast src))))]
       [(and (eq? head-sym 'quasiquote) (= (length elems) 2))
        (qq-cons-ast
         src
         (qq-symbol-ast c 'quasiquote src s)
         (qq-cons-ast src
                      (parse-quasiquote-template
                       c (cadr elems) (add1 depth) src)
                      (qq-null-ast src)))]
       [(and (= depth 1) (>= (length elems) 3)
             (identifier? (list-ref elems (- (length elems) 2)))
             (eq? (stx-e (list-ref elems (- (length elems) 2))) 'unquote))
        (define n (length elems))
        (define prefix (take elems (- n 2)))
        (define tail-ast (parse-expr c (list-ref elems (sub1 n)) src))
        (qq-fold-elements c prefix tail-ast depth src)]
       [(eq? head-sym '#%vector)
        ;; `#%vector` is a syntax list whose elements are its payload.
        (define vec-elems (cdr elems))
        (define list-ast
          (qq-fold-elements c vec-elems (qq-null-ast src) depth src))
        (make-s-prim src 'list->vector (list list-ast))]
       [(memq head-sym '(#%utf8 #%string #%bytes))
        (quoted-constant c (stx->datum s) src s)]
       [else
        (qq-fold-elements c elems (qq-null-ast src) depth src)])]
       [else
        (define tail-ast
          (if tail
              (parse-quasiquote-template c tail depth src)
              (qq-null-ast src)))
        (qq-fold-elements c elems tail-ast depth src)])]))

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
     (quoted-constant c d src s)]
    [(quote-syntax)
     (bad "quote-syntax is only valid at expansion time")]
    [(#%datum)
     (unless (and els (= (length els) 2))
       (bad "#%datum expects one datum"))
     (quoted-constant c (stx->datum (cadr els)) src s)]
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
     (parse-lambda c s (cadr els) (cddr els) src #:allow-rest? #t)]
    [(#%case-lambda)
     ;; Macro-expanded clauses are (lambda formals body ...).  Clause formals
     ;; may be proper lists, dotted lists, or a bare rest identifier.
     (define clauses
       (for/list ([cl (in-list (cdr els))])
         (define cl-src (src-of cl src))
         (define ces (syntax-list-elements cl))
         (unless (and ces (pair? ces)
                      (eq? (syntax-head-symbol cl) 'lambda)
                      (>= (length ces) 3))
           (scheme-fail 'scheme-parse
                        "case-lambda clause must be (lambda formals body ...)"
                        (datum-of cl) cl-src))
         (parse-lambda c cl (cadr ces) (cddr ces) cl-src
                       #:allow-rest? #t #:who 'case-lambda)))
     (make-s-case-lambda src clauses)]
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
    [(quasiquote)
     (unless (and els (= (length els) 2))
       (bad "quasiquote expects one template"))
     (parse-quasiquote-template c (cadr els) 1 src)]
    [(unquote unquote-splicing)
     (bad (format "~a is only valid inside quasiquote" head))]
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
     (define c (pctx scope-world path 0 0))
     (define funs-rev '())
     (define globals-rev '())
     (define next-top-expr (box 0))

     ;; ---------------------------------------------------------------------
     ;; module-level form handlers

     (define (parse-define-struct! f es)
       (unless (= (length es) 3)
         (scheme-fail 'scheme-parse "malformed #%define-struct"
                      (datum-of f) (src-of f)))
       (define name-id (cadr es))
       (unless (identifier? name-id)
         (scheme-fail 'scheme-parse
                      "define-struct name must be an identifier"
                      (datum-of f) (src-of f)))
       (define fields-el (syntax-list-elements (caddr es)))
       (unless (and fields-el (andmap identifier? fields-el))
         (scheme-fail 'scheme-parse
                      "define-struct fields must be an identifier list"
                      (datum-of f) (src-of f)))
       (define fields (map stx-e fields-el))
       (define name (stx-e name-id))
       (define type-key (scheme-module-key path name))
       (define tdecl (lookup-type-decl decls type-key))
       (unless tdecl
         (scheme-fail 'scheme-parse
                      (format "missing type declaration for: ~a" name)
                      (datum-of f) (src-of f)))
       (define type-code (scheme-record-decl-type-code tdecl))
       (define (gen-fun gname formals body [src (src-of f)])
         (define key (scheme-module-key path gname))
         (define fdecl (lookup-decl decls key))
         (unless (and fdecl (scheme-fun-decl? fdecl))
           (scheme-fail 'scheme-parse
                        (format "missing generated function declaration: ~a"
                                gname)
                        (datum-of f) src))
         (make-scheme-fun (scheme-fun-decl-label fdecl)
                          gname formals body src))
       (define formal-entries
         (for/list ([fm (in-list fields)])
           (define key (fresh-local-key! c fm))
           (list fm key)))
       (define ctor-formals
         (for/list ([ent (in-list formal-entries)])
           (make-scheme-formal (cadr ent) (car ent))))
       (define ctor-fields
         (for/list ([ent (in-list formal-entries)])
           (make-s-local (src-of f) (cadr ent))))
       (define pred-key (fresh-local-key! c 'v))
       (define pred-formals
         (list (make-scheme-formal pred-key 'v)))
       (define pred-body
         (make-s-record-pred (src-of f) type-code
                             (make-s-local (src-of f) pred-key)))
       (define accessor-funs
         (for/list ([fm (in-list fields)] [i (in-naturals)])
           (define akey (fresh-local-key! c 'v))
           (define aname
             (string->symbol
              (string-append (symbol->string name) "-"
                             (symbol->string fm))))
           (gen-fun aname
                    (list (make-scheme-formal akey 'v))
                    (make-s-record-ref (src-of f) type-code i
                                       (make-s-local (src-of f) akey)))))
       (define gen-funs
         (append
          (list (gen-fun name ctor-formals
                         (make-s-record-new (src-of f) type-code
                                            ctor-fields)))
          (list (gen-fun
                 (string->symbol
                  (string-append (symbol->string name) "?"))
                 pred-formals pred-body))
          accessor-funs))
       (for ([gf (in-list gen-funs)])
         (set! funs-rev (cons gf funs-rev))))

     (define (parse-define-values! f es)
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
                      globals-rev))]))

     ;; ---------------------------------------------------------------------
     ;; module body in source order

     (for ([entry (in-list entries)])
       (define f (car entry))
       (define es (syntax-list-elements f))
       (cond
         [(and es (memq (stx-e (car es)) '(require provide)))
          (void)]
         [(and es (eq? (stx-e (car es)) '#%define-struct))
          (parse-define-struct! f es)]
         [(and es (eq? (stx-e (car es)) '#%define-values))
          (parse-define-values! f es)]
         [else
          ;; Module-body expression: evaluate for effect in source order by
          ;; storing the result into a deterministic hidden global cell.
          (define init (parse-expr c f (src-of f)))
          (define idx (unbox next-top-expr))
          (set-box! next-top-expr (add1 idx))
          (set! globals-rev
                (cons (make-scheme-global
                       (scheme-top-expr-label path idx)
                       (string->symbol (format "%top-expr-~a" idx))
                       init
                       (src-of f))
                      globals-rev))]))

     (define parsed-module
       (make-scheme-module path
                           (reverse funs-rev)
                           (reverse globals-rev)))
     ;; Synthesize hidden callable closures for primitives referenced as
     ;; first-class values and prepend their globals so module init runs before
     ;; any user global initializer.
     (define prim-names (collect-prim-ref-names parsed-module))
     (define prim-globals
       (if (null? prim-names)
           '()
           (synthesize-prim-value-globals
            path prim-names
            (lambda (base)
              (fresh-local-key! c base))
            (and (pair? (scheme-module-funs parsed-module))
                 (scheme-fun-src
                  (car (scheme-module-funs parsed-module)))))))
     (values (make-scheme-module path
                                 (scheme-module-funs parsed-module)
                                 (append prim-globals
                                         (scheme-module-globals parsed-module)))
             '()))))
