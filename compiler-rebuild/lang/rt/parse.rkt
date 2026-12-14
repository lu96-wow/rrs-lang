#lang racket/base

;; rt parser: expanded syntax + declarations -> raw AST (s-exp).
;;
;; The parser performs local binder resolution itself:
;;   * function formals: one local scope for the whole formal list;
;;   * block-level define-var / (define (τ x) ...): names are letrec-bound for
;;     the whole block; initializers run at the declaration position;
;;   * let: SEQUENTIAL binding.  Binding i's initializer sees only bindings
;;     0..i-1; each binding gets its own local scope, so shadowing works and
;;     forward references inside the same let are unbound.
;;
;; Names are resolved through common scope tables to printable hname/key data.
;; AST node types are left #f for the check pass.

(provide parse-rt-module
         prim-name?
         prim-arity)

(require racket/list
         racket/match
         racket/string
         "../../common/api.rkt"
         "../../macro/model.rkt"
         "datum.rkt"
         "types.rkt"
         "names.rkt"
         "declare.rkt"
         "literal.rkt"
         "errors.rkt")

;; ---------------------------------------------------------------------------
;; primitive table

(define prim-arity-table
  (hash
   '+ '(2 . 2) '- '(2 . 2) '* '(2 . 2) '/ '(2 . 2) 'rem '(2 . 2) 'neg '(1 . 1)
   'band '(2 . 2) 'bor '(2 . 2) 'bxor '(2 . 2) 'bnot '(1 . 1)
   'shl '(2 . 2) 'shr '(2 . 2) 'sar '(2 . 2)
   '= '(2 . 2) '!= '(2 . 2) '< '(2 . 2) '<=' '(2 . 2) '> '(2 . 2) '>= '(2 . 2)
   'land '(2 . 2) 'lor '(2 . 2) 'lnot '(1 . 1)
   'ptr-add '(2 . 2) 'ptr-sub '(2 . 2) 'ptr-diff '(2 . 2)
   'ptr-null '(0 . 0) 'ptr-null? '(1 . 1)
   'make-foreign '(1 . 1) 'foreign? '(1 . 1) 'foreign-ptr '(1 . 1)
   'value-tag '(1 . 1) 'unsafe-borrow '(1 . 1)
   'load '(3 . 3) 'store '(4 . 4)
   'sizeof '(1 . 1) 'alignof '(1 . 1) 'offsetof '(2 . 2)
   'array-bytes '(1 . 1)))

(define type-taking-prims '(load store sizeof alignof offsetof array-bytes
                            truncate zext sext bitcast
                            object-as-layout layout-as-object))
(define place-prims '(field-ref index-ref deref))

(define (prim-name? n)
  (memq n '(+ - * / rem neg band bor bxor bnot shl shr sar
             = != < <= > >= land lor lnot
             ptr-add ptr-sub ptr-diff ptr-null ptr-null?
             make-foreign foreign? foreign-ptr value-tag unsafe-borrow
             load store sizeof alignof offsetof array-bytes
             get-addr field-ref index-ref deref
             truncate zext sext bitcast object-as-layout layout-as-object)))

(define (prim-arity n) (hash-ref prim-arity-table n #f))

;; ---------------------------------------------------------------------------
;; parse context

(struct pctx
  (decls path module-scope
   type-env fun-by-key fun-by-label global-by-key global-by-label
   fun-decl-by-key fun-decl-by-label struct-by-key)
  #:transparent)

(define (build-pctx decls path module-scope)
  (define type-env (make-hash))
  (for ([td (in-list (rt-declarations-types decls))])
    (when (type-decl? td)
      (hash-set! type-env (type-decl-key td) (type-decl-type td))))
  (define fun-by-key (make-hash))
  (define fun-by-label (make-hash))
  (define fun-decl-by-key (make-hash))
  (define fun-decl-by-label (make-hash))
  (for ([fd (in-list (rt-declarations-funs decls))])
    (hash-set! fun-by-key (fun-decl-key fd) (list (fun-decl-key fd) (fun-decl-label fd)))
    (hash-set! fun-by-label (fun-decl-label fd) fd)
    (hash-set! fun-decl-by-key (fun-decl-key fd) fd)
    (hash-set! fun-decl-by-label (fun-decl-label fd) fd))
  (define global-by-key (make-hash))
  (define global-by-label (make-hash))
  (for ([gd (in-list (rt-declarations-globals decls))])
    (hash-set! global-by-key (global-decl-key gd) gd)
    (hash-set! global-by-label (global-decl-label gd) gd))
  (define struct-by-key (make-hash))
  (for ([sd (in-list (rt-declarations-structs decls))])
    (hash-set! struct-by-key (struct-decl-key sd) sd))
  (pctx decls path module-scope
        type-env fun-by-key fun-by-label global-by-key global-by-label
        fun-decl-by-key fun-decl-by-label struct-by-key))

(define (els s) (and (stx? s) (syntax-list-elements s)))
(define (head-name s)
  (define e (els s))
  (and e (identifier? (car e)) (stx-e (car e))))

(define (src-of s [fallback #f]) (syntax-src s fallback))

;; ---------------------------------------------------------------------------
;; type lookup and primitive type parsing (same function as declare)

(define (lookup-type-key-in c id)
  (define b (resolve id phase-runtime 'type (lambda (_p _s _n) #f)))
  (cond
    [(eq? b 'ambiguous) (rt-fail 'rt-parse "ambiguous type name" (stx->datum id))]
    [(binding? b)
     (define p (binding-payload b))
     (cond
       [(rt-binding? p) (rt-binding-key p)]
       [else (hname->datum (binding-hname b))])]
    [else #f]))

(define (parse-type-in c form)
  (parse-type-syntax form
                     (lambda (id) (lookup-type-key-in c id))
                     (pctx-type-env c)
                     (pctx-fun-by-key c)
                     (pctx-fun-by-label c)))

;; ---------------------------------------------------------------------------
;; local bindings

(define (install-local-binding! id type src)
  ;; id already carries its local scope.
  (define key (make-key (stx-e id)))
  (define key-datum (local-key-datum key))
  (with-handlers ([exn:fail?
                   (lambda (e)
                     (rt-fail 'rt-parse
                              (format "duplicate local name: ~a" (stx-e id))
                              (stx->datum id) src))])
    (add-binding! (stx-scopes id) 'value (stx-e id)
                  (make-binding 'variable
                                (make-rt-binding 'value key-datum type)
                                (hname 'value key-datum (stx-e id)))
                  phase-runtime #f))
  key-datum)

(define (resolve-value id c)
  (define b (resolve id phase-runtime 'value (lambda (_p _s _n) #f)))
  (cond
    [(eq? b 'ambiguous)
     (rt-fail 'rt-parse "ambiguous variable" (stx->datum id) (src-of id))]
    [(not (binding? b))
     (rt-fail 'rt-parse (format "unbound variable: ~a" (stx->datum id))
              (stx->datum id) (src-of id))]
    [else
     (define p (binding-payload b))
     (cond
       [(and (rt-binding? p) (rt-value-binding? p))
        (values (rt-binding-key p) (rt-binding-type p))]
       [(and (rt-binding? p) (rt-procedure-binding? p))
        (rt-fail 'rt-parse
                 (format "function name is not a value: ~a" (stx->datum id))
                 (stx->datum id) (src-of id))]
       [else
        (rt-fail 'rt-parse
                 (format "unbound variable: ~a" (stx->datum id))
                 (stx->datum id) (src-of id))])]))

(define (resolve-function id c)
  (define b (resolve id phase-runtime 'value (lambda (_p _s _n) #f)))
  (cond
    [(eq? b 'ambiguous)
     (rt-fail 'rt-parse "ambiguous function" (stx->datum id) (src-of id))]
    [(not (binding? b))
     (rt-fail 'rt-parse (format "unbound function: ~a" (stx->datum id))
              (stx->datum id) (src-of id))]
    [else
     (define p (binding-payload b))
     (unless (and (rt-binding? p) (rt-procedure-binding? p))
       (rt-fail 'rt-parse
                (format "not a function: ~a" (stx->datum id))
                (stx->datum id) (src-of id)))
     (define key (rt-binding-key p))
     (define fd (hash-ref (pctx-fun-decl-by-key c) key #f))
     (unless fd
       (rt-fail 'rt-parse
                (format "missing function declaration: ~a" (stx->datum id))
                (stx->datum id) (src-of id)))
     (values key (fun-decl-label fd) fd)]))

;; ---------------------------------------------------------------------------
;; module entry

(define (parse-rt-module macro-module decls)
  (with-rt-diagnostics
   (lambda ()
     (define path (macro-module-path macro-module))
     (define module-scope (macro-module-scope macro-module))
     (define forms (normalize-rt-module-forms (macro-module-syntax macro-module)))
     (define c (build-pctx decls path module-scope))
     (define funs-rev '())
     (define globals-rev '())
     (for ([f (in-list forms)])
       (define head (head-name f))
       (define src (src-of f))
       (cond
         [(memq head '(struct layout-struct require provide replace layout-bind bind-rt-entry))
          (void)]
         [(form-function-header f)
          => (lambda (h)
               (set! funs-rev (cons (parse-function-form c f h) funs-rev)))]
         [(form-variable-decl f)
          => (lambda (v)
               (set! globals-rev
                     (cons (parse-module-variable c f v) globals-rev)))]
         [else
          (rt-fail 'rt-parse
                   (format "unsupported module-level form: ~a" (stx->datum f))
                   (stx->datum f) src)]))
     (values
      (make-rt-module path
                      (rt-declarations-types decls)
                      (rt-declarations-structs decls)
                      (reverse globals-rev)
                      (reverse funs-rev)
                      (rt-declarations-exports decls)
                      (rt-declarations-imports decls)
                      #f)
      '()))))

(define (parse-module-variable c form v)
  (match-define (list 'var name-id type-syn init-syn) v)
  (define-values (key type) (resolve-value name-id c))
  (define gd (hash-ref (pctx-global-by-key c) key #f))
  (unless gd
    (rt-fail 'rt-parse (format "missing global declaration: ~a" (stx->datum name-id))
             (stx->datum name-id) (src-of form)))
  (define init
    (and init-syn (parse-expr c init-syn (src-of form))))
  (make-global-decl key (global-decl-label gd) type init))

(define (parse-function-form c form h)
  (match-define (list 'header name-id formals ret body-syn) h)
  (define-values (key label fd) (resolve-function name-id c))
  (define sc (new-scope 'local))
  ;; Pair each formal with its declared signature entry by position.
  (define decl-formal-types (fun-decl-param-types fd))
  (define typed-formals
    (for/list ([fm (in-list formals)] [i (in-naturals)])
      (match (els fm)
        [(list t v)
         (define fm* (add-scope-to-syntax fm sc))
         (define v* (cadr (els fm*)))
         (define type (if (< i (length decl-formal-types))
                          (list-ref decl-formal-types i)
                          (parse-type-in c t)))
         (define key* (install-local-binding! v* type (src-of fm)))
         (make-typed-formal key* type (stx-e v*))]
        [_ (rt-fail 'rt-parse "bad formal" (stx->datum fm) (src-of fm))])))
  (define body*
    (for/list ([b (in-list body-syn)])
      (add-scope-to-syntax b sc)))
  (define body-ast (parse-block c body* (lambda () (src-of form)) (src-of form)))
  (make-typed-fun label (stx-e name-id) typed-formals (fun-decl-ret fd)
                  body-ast (src-of form)))

;; ---------------------------------------------------------------------------
;; blocks and sequential let

;; parse-block : ctx x (listof stx) x parent-src -> raw ast (begin)
(define (parse-block c forms parent-src form-src)
  (define sc (new-scope 'local))
  (define forms0 (normalize-rt-module-forms forms))
  (define forms* (for/list ([f (in-list forms0)]) (add-scope-to-syntax f sc)))
  ;; Collect block-level variable declarations (define-var, define variable,
  ;; lambda-ptr declaration sugar) and bind them for the whole block.
  (define decl-forms
    (for/list ([f (in-list forms*)]
               #:when (or (eq? (head-name f) 'define-var)
                          (and (eq? (head-name f) 'define)
                               (form-variable-decl f))))
      f))
  (for ([f (in-list decl-forms)])
    (define v (form-variable-decl f))
    (unless v
      (rt-fail 'rt-parse "bad block variable declaration" (stx->datum f) (src-of f)))
    (match-define (list 'var name-id type-syn init-syn) v)
    (define type (parse-type-in c type-syn))
    (install-local-binding! name-id type (src-of f)))
  (define exprs
    (for/list ([f (in-list forms*)])
      (define head (head-name f))
      (cond
        [(or (eq? head 'define-var)
             (and (eq? head 'define) (form-variable-decl f)))
         (define v (form-variable-decl f))
         (match-define (list 'var name-id type-syn init-syn) v)
         (define-values (key type) (resolve-value name-id c))
         (define init (and init-syn (parse-expr c init-syn (src-of f))))
         (ast-define-var (src-of f) type key init)]
        [(eq? head 'define-fun)
         (rt-fail 'rt-parse "define-fun is only allowed at module top level"
                  (stx->datum f) (src-of f))]
        [(eq? head 'define)
         (rt-fail 'rt-parse "bad block define" (stx->datum f) (src-of f))]
        [else (parse-expr c f (src-of f))])))
  (ast-begin (or form-src parent-src) #f exprs))

(define (parse-let c s e)
  ;; e = (let bindings body ...)
  (define bindings-syn (els (cadr e)))
  (define body-syn (cddr e))
  (define n (length bindings-syn))
  (define scs (for/list ([_ (in-range n)]) (new-scope 'local)))
  (define binding-asts
    (for/list ([b (in-list bindings-syn)] [i (in-naturals)])
      (define be (els b))
      (match be
        [(list bform init)
         (match (els bform)
           [(list t v)
            (define type (parse-type-in c t))
            ;; init_i sees all *earlier* let scopes, never its own or later.
            (define init* (for/fold ([x init]) ([sc (in-list (take scs i))])
                            (add-scope-to-syntax x sc)))
            (define init-ast (parse-expr c init* (src-of b)))
            ;; id_i carries earlier scopes + its own scope.
            (define v* (for/fold ([x v]) ([sc (in-list (take scs (add1 i)))])
                         (add-scope-to-syntax x sc)))
            (define key (install-local-binding! v* type (src-of b)))
            (make-let-binding key type init-ast (src-of b))]
           [_ (rt-fail 'rt-parse "bad let binding shape" (stx->datum b) (src-of b))])]
        [_ (rt-fail 'rt-parse "bad let binding" (stx->datum b) (src-of b))])))
  (define body* (for/list ([f (in-list body-syn)])
                  (for/fold ([x f]) ([sc (in-list scs)])
                    (add-scope-to-syntax x sc))))
  (define body-ast (parse-block c body* (src-of s) (src-of s)))
  (ast-let (src-of s) #f binding-asts body-ast))

;; ---------------------------------------------------------------------------
;; expressions

(define (parse-expr c s [parent-src #f])
  (define src (src-of s parent-src))
  (define v (stx-e s))
  (cond
    [(exact-integer? v) (ast-literal src #f v)]
    [(boolean? v) (ast-literal src #f v)]
    [(identifier? s)
     (define-values (key type) (resolve-value s c))
     (ast-var src type key)]
    [(and (pair? v) (compiler-form? s))
     (parse-compiler-form c s src)]
    [(pair? v) (parse-pair c s src)]
    [else
     (rt-fail 'rt-parse (format "unsupported expression: ~a" (stx->datum s))
              (stx->datum s) src)]))

(define (parse-compiler-form c s src)
  (cond
    [(char-form? s)
     (ast-literal src #f (eval-char-form s src))]
    [(string-form? s)
     (ast-literal src #f (eval-string-form s src))]
    [(bytes-form? s)
     (ast-literal src #f (eval-bytes-form s src))]
    [(vector-form? s)
     (define es (els s))
     (define elems (for/list ([x (in-list (cdr es))]) (parse-expr c x src)))
     (ast-vector-literal src #f #f elems)]
    [else
     (rt-fail 'rt-parse (format "unknown compiler form: ~a" (stx->datum s))
              (stx->datum s) src)]))

(define (parse-pair c s src)
  (define e (els s))
  (define head (head-name s))
  (define (bad why)
    (rt-fail 'rt-parse (format "~a: ~a" why (stx->datum s)) (stx->datum s) src))
  (case head
    [(if)
     (match e
       [(list _ test then else)
        (ast-if src #f (parse-expr c test src) (parse-expr c then src)
                (parse-expr c else src))]
       [_ (bad "bad if")])]
    [(when)
     (match e
       [(list _ test body ...)
        (ast-when src #f
                  (parse-expr c test src)
                  (parse-block c body src src))]
       [_ (bad "bad when")])]
    [(while)
     (match e
       [(list _ test body ...)
        (ast-while src #f
                   (parse-expr c test src)
                   (parse-block c body src src))]
       [_ (bad "bad while")])]
    [(begin)
     (parse-block c (cdr e) src src)]
    [(let)
     (match e
       [(list _ bindings body ...) (parse-let c s e)]
       [_ (bad "bad let")])]
    [(set!)
     (match e
       [(list _ target rhs)
        (ast-set src #f (parse-place c target src) (parse-expr c rhs src))]
       [_ (bad "bad set!")])]
    [(return)
     (match e
       [(list _) (ast-return src #f #f)]
       [(list _ v) (ast-return src #f (parse-expr c v src))]
       [_ (bad "bad return")])]
    [(lambda-ptr)
     (match e
       [(list _ f)
        (unless (identifier? f) (bad "lambda-ptr needs a function name"))
        (define-values (_key label _fd) (resolve-function f c))
        (ast-lambda-ptr src (list 'lambda-ptr label) label)]
       [_ (bad "bad lambda-ptr")])]
    [(lambda-ptr-call)
     (match e
       [(list _ fp args ...)
        (ast-call-ptr src #f (parse-expr c fp src)
                      (for/list ([a (in-list args)]) (parse-expr c a src)))]
       [_ (bad "bad lambda-ptr-call")])]
    [(get-addr)
     (match e
       [(list _ x)
        (ast-addr-of src #f (parse-place c x src))]
       [_ (bad "bad get-addr")])]
    [(field-ref index-ref deref)
     (define p (parse-place c s src))
     (ast-read src #f p)]
    [(make)
     (match e
       [(list _ tname fields ...)
        (define st (parse-type-in c tname))
        (define fs
          (for/list ([fld (in-list fields)])
            (match (els fld)
              [(list fname val)
               (unless (identifier? fname) (bad "make field name must be identifier"))
               (cons (make-field-key fname) (parse-expr c val src))]
              [_ (bad "make field must be (name expr)")])))
        (ast-make src #f st fs)]
       [_ (bad "bad make")])]
    [(make-zero)
     (match e
       [(list _ tname) (ast-zero src #f (parse-type-in c tname))]
       [_ (bad "bad make-zero")])]
    [(array-of)
     (match e
       [(list _ tname elems ...)
        (define et (parse-type-in c tname))
        (ast-array-of src (make-array et (length elems)) et
                      (for/list ([x (in-list elems)]) (parse-expr c x src)))]
       [_ (bad "bad array-of")])]
    [(sizeof alignof array-bytes)
     (match e
       [(list _ tname)
        (ast-prim src #f head (list (parse-type-in c tname)))]
       [_ (bad (format "bad ~a" head))])]
    [(offsetof)
     (match e
       [(list _ tname fld)
        (unless (identifier? fld) (bad "offsetof field must be identifier"))
        (ast-prim src #f 'offsetof
                  (list (parse-type-in c tname) (make-field-key fld)))]
       [_ (bad "bad offsetof")])]
    [(layout-addr layout-end layout-size layout-align)
     (match e
       [(list _ name)
        (define kind (string->symbol (substring (symbol->string head) 7)))
        (ast-literal src #f (list 'layout-ref (stx-e name) kind))]
       [_ (bad (format "bad ~a" head))])]
    [(load)
     (match e
       [(list _ tname p off)
        (ast-prim src #f 'load
                  (list (parse-type-in c tname)
                        (parse-expr c p src) (parse-expr c off src)))]
       [_ (bad "bad load")])]
    [(store)
     (match e
       [(list _ tname p off val)
        (ast-prim src #f 'store
                  (list (parse-type-in c tname)
                        (parse-expr c p src) (parse-expr c off src)
                        (parse-expr c val src)))]
       [_ (bad "bad store")])]
    [(truncate zext sext bitcast)
     (match e
       [(list _ tname x)
        (ast-prim src #f head (list (parse-type-in c tname) (parse-expr c x src)))]
       [_ (bad (format "bad ~a" head))])]
    [(object-as-layout layout-as-object)
     (match e
       [(list _ x tname)
        (ast-prim src #f head (list (parse-expr c x src) (parse-type-in c tname)))]
       [_ (bad (format "bad ~a" head))])]
    [(asm) (parse-asm c s src)]
    [(define-var define-fun lambda)
     (rt-fail 'rt-parse "definition not allowed here: " (stx->datum s) src)]
    [else
     (cond
       [(and (identifier? (car e))
             (resolve-function-head? (car e) c))
        (define-values (key _label fd) (resolve-function (car e) c))
        (ast-call src (fun-decl-ret fd) key
                  (for/list ([a (in-list (cdr e))]) (parse-expr c a src)))]
       [(prim-name? head)
        (define ar (prim-arity head))
        (when ar
          (unless (= (length (cdr e)) (car ar))
            (bad (format "~a expects ~a argument(s), got ~a"
                         head (car ar) (length (cdr e))))))
        (ast-prim src #f head
                  (for/list ([a (in-list (cdr e))]) (parse-expr c a src)))]
       [else (bad (format "unknown function or primitive: ~a" head))])]))

(define (resolve-function-head? id c)
  (define b (resolve id phase-runtime 'value (lambda (_p _s _n) #f)))
  (and (binding? b)
       (let ([p (binding-payload b)])
         (and (rt-binding? p) (rt-procedure-binding? p)))))

;; ---------------------------------------------------------------------------
;; places

(define (parse-place c s src)
  (cond
    [(identifier? s)
     (define-values (key type) (resolve-value s c))
     (place-var (src-of s src) type key)]
    [(and (pair? (stx-e s)) (memq (head-name s) place-prims))
     (define e (els s))
     (case (head-name s)
       [(field-ref)
        (match e
          [(list _ base fld)
           (unless (identifier? fld)
             (rt-fail 'rt-parse "field name must be an identifier"
                      (stx->datum fld) (src-of fld src)))
           (place-field (src-of s src) #f (parse-place c base src)
                        (make-field-key fld))]
          [_ (rt-fail 'rt-parse "bad field-ref" (stx->datum s) (src-of s src))])]
       [(index-ref)
        (match e
          [(list _ base idx)
           (place-index (src-of s src) #f (parse-place c base src)
                        (parse-expr c idx (src-of s src)))]
          [_ (rt-fail 'rt-parse "bad index-ref" (stx->datum s) (src-of s src))])]
       [(deref)
        (match e
          [(list _ p)
           (place-deref (src-of s src) #f (parse-expr c p (src-of s src)) #f)]
          [(list _ p tname)
           (place-deref (src-of s src) #f (parse-expr c p (src-of s src))
                        (parse-type-in c tname))]
          [_ (rt-fail 'rt-parse "bad deref" (stx->datum s) (src-of s src))])]
       [else (rt-fail 'rt-parse "bad place" (stx->datum s) (src-of s src))])]
    [else
     (rt-fail 'rt-parse "set!/get-addr target must be a variable, field-ref, index-ref, or deref"
              (stx->datum s) (or (src-of s) src))]))

;; ---------------------------------------------------------------------------
;; asm

(define (parse-asm c s src)
  (match (els s)
    [(list _ bind-form effects-form instr ...)
     (define-values (binds) (parse-asm-bind c bind-form src))
     (define effects (parse-asm-effects effects-form src))
     (define-values (fixed instrs)
       (for/fold ([fixed '()] [ins '()]) ([i (in-list instr)])
         (define h (head-name i))
         (cond
           [(eq? h 'fixed-reg)
            (match (els i)
              [(list _ v preg)
               (unless (and (identifier? v) (or (identifier? preg) (symbol? (stx-e preg))))
                 (rt-fail 'rt-parse "bad fixed-reg" (stx->datum i) (src-of i src)))
               (values (append fixed (list (list (stx-e v) (stx-e preg))))
                       ins)]
              [_ (rt-fail 'rt-parse "bad fixed-reg" (stx->datum i) (src-of i src))])]
           [else
            (values fixed
                    (append ins (list (list (stx->datum i) (src-of i src)))))])))
     (ast-asm src #f binds fixed effects instrs)]
    [_ (rt-fail 'rt-parse "bad asm" (stx->datum s) src)]))

(define (parse-asm-bind c bind-form src)
  (match (els bind-form)
    [(list _ entries)
     (define es (els entries))
     (for/list ([entry (in-list (or es '()))])
       (define ee (els entry))
       (cond
         [(and ee (eq? (stx-e (car ee)) 'temp))
          (match ee
            [(list _ v tform)
             (unless (identifier? v)
               (rt-fail 'rt-parse "asm temp vreg must be an identifier"
                        (stx->datum v) (src-of entry src)))
             (list (stx-e v) 'temp #f (parse-type-in c tform))]
            [_ (rt-fail 'rt-parse "bad asm temp bind" (stx->datum entry) (src-of entry src))])]
         [else
          (match ee
            [(list mode var v)
             (define m (stx-e mode))
             (unless (memq m '(in out inout))
               (rt-fail 'rt-parse "asm bind mode must be in/out/inout/temp"
                        (stx->datum entry) (src-of entry src)))
             (unless (identifier? var)
               (rt-fail 'rt-parse "asm bind rt variable must be an identifier"
                        (stx->datum var) (src-of var src)))
             (unless (identifier? v)
               (rt-fail 'rt-parse "asm vreg must be an identifier"
                        (stx->datum v) (src-of v src)))
             (define-values (key type) (resolve-value var c))
             (list (stx-e v) m key type)]
            [_ (rt-fail 'rt-parse "bad asm bind entry" (stx->datum entry) (src-of entry src))])]))]
    [_ (rt-fail 'rt-parse "bad asm bind" (stx->datum bind-form) src)]))

(define (parse-asm-effects effects-form src)
  (define ee (els effects-form))
  (if (and ee (eq? (stx-e (car ee)) 'effects))
      (for/list ([x (in-list (cdr ee))])
        (define e (stx-e x))
        (unless (memq e '(:memory-read :memory-write :memory :trap
                          :csr-read :csr-write :csr))
          (rt-fail 'rt-parse (format "unknown asm effect: ~a" e) e (src-of x src)))
        e)
      (rt-fail 'rt-parse "bad asm effects" (stx->datum effects-form) src)))
