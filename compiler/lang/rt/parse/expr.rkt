#lang racket/base

;; rt expression, block, sequential let, and place parsing.

(provide parse-block
         parse-expr)

(require racket/list
         racket/match
         "../../../common/api.rkt"
         "../datum.rkt"
         "../types.rkt"
         "../names.rkt"
         "../literal.rkt"
         "../prim.rkt"
         "../declare/forms.rkt"
         "../errors.rkt"
         "context.rkt"
         "asm.rkt")

(define place-prims '(field-ref index-ref deref))

;; ---------------------------------------------------------------------------
;; blocks and sequential let

;; parse-block-exprs : ctx x (listof stx) x parent-src x form-src -> (listof raw ast)
(define (parse-block-exprs c forms parent-src form-src)
  (define sc (new-scope (pctx-world c) 'local))
  (define forms0 (normalize-rt-module-forms forms))
  (define forms* (for/list ([f (in-list forms0)]) (add-scope-to-syntax f sc)))
  ;; Collect block-level variable declarations (define-var, define variable,
  ;; lambda-ptr declaration sugar) and bind them for the whole block.
  (define decl-forms
    (for/list ([f (in-list forms*)]
               #:when (or (eq? (syntax-head-symbol f) 'define-var)
                          (and (eq? (syntax-head-symbol f) 'define)
                               (form-variable-decl f))))
      f))
  (for ([f (in-list decl-forms)])
    (define v (form-variable-decl f))
    (unless v
      (rt-fail 'rt-parse "bad block variable declaration" (stx->datum f) (src-of f)))
    (match-define (list 'var name-id type-syn init-syn) v)
    (define type (parse-type-in c type-syn))
    (install-local-binding! c name-id type (src-of f)))
  (for/list ([f (in-list forms*)])
    (define head (syntax-head-symbol f))
    (cond
      [(or (eq? head 'define-var)
           (and (eq? head 'define) (form-variable-decl f)))
       (define v (form-variable-decl f))
       (match-define (list 'var name-id type-syn init-syn) v)
       (define-values (key type) (resolve-value name-id c))
       (define init (and init-syn (parse-expr c init-syn (src-of f))))
       (ast-define-var (src-of f) key type init)]
      [(or (eq? head 'define-fun) (eq? head 'define-var))
       (reject-user-internal-define! f 'rt-parse)]
      [(eq? head 'define-const)
       (rt-fail 'rt-parse
                "define-const is only allowed at module top level"
                (stx->datum f) (src-of f))]
      [(eq? head 'define)
       (rt-fail 'rt-parse "bad block define" (stx->datum f) (src-of f))]
      [else (parse-expr c f (src-of f))])))

;; parse-block : ctx x (listof stx) x parent-src -> raw ast (begin)
(define (parse-block c forms parent-src form-src)
  (ast-block (or form-src parent-src) #f
             (parse-block-exprs c forms parent-src form-src)))

(define (parse-let c s e)
  ;; e = (let bindings body ...)
  (define bindings-syn (syntax-list-elements (cadr e)))
  (define body-syn (cddr e))
  (define n (length bindings-syn))
  (define scs (for/list ([_ (in-range n)]) (new-scope (pctx-world c) 'local)))
  (define binding-asts
    (for/list ([b (in-list bindings-syn)] [i (in-naturals)])
      (define be (syntax-list-elements b))
      (match be
        [(list bform init)
         (match (syntax-list-elements bform)
           [(list t v)
            (define type (parse-type-in c t))
            ;; init_i sees all *earlier* let scopes, never its own or later.
            (define init* (for/fold ([x init]) ([sc (in-list (take scs i))])
                            (add-scope-to-syntax x sc)))
            (define init-ast (parse-expr c init* (src-of b)))
            ;; id_i carries earlier scopes + its own scope.
            (define v* (for/fold ([x v]) ([sc (in-list (take scs (add1 i)))])
                         (add-scope-to-syntax x sc)))
            (define key (install-local-binding! c v* type (src-of b)))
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
     (define es (syntax-list-elements s))
     (define elems (for/list ([x (in-list (cdr es))]) (parse-expr c x src)))
     (ast-vector-literal src #f #f elems)]
    [else
     (rt-fail 'rt-parse (format "unknown compiler form: ~a" (stx->datum s))
              (stx->datum s) src)]))

(define (parse-pair c s src)
  (define e (syntax-list-elements s))
  (define head (syntax-head-symbol s))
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
        (define-values (_key label fd) (resolve-function f c))
        (ast-lambda-ptr src
                        (list 'lambda-ptr
                              (fun-decl-param-types fd)
                              (fun-decl-ret fd))
                        label)]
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
            (match (syntax-list-elements fld)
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
        (ast-prim src #f head
                  (list (make-prim-type (parse-type-in c tname))))]
       [_ (bad (format "bad ~a" head))])]
    [(offsetof)
     (match e
       [(list _ tname fld)
        (unless (identifier? fld) (bad "offsetof field must be identifier"))
        (ast-prim src #f 'offsetof
                  (list (make-prim-type (parse-type-in c tname))
                        (make-prim-field (make-field-key fld))))]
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
                  (list (make-prim-type (parse-type-in c tname))
                        (parse-expr c p src) (parse-expr c off src)))]
       [_ (bad "bad load")])]
    [(store)
     (match e
       [(list _ tname p off val)
        (ast-prim src #f 'store
                  (list (make-prim-type (parse-type-in c tname))
                        (parse-expr c p src) (parse-expr c off src)
                        (parse-expr c val src)))]
       [_ (bad "bad store")])]
    [(truncate zext sext bitcast)
     (match e
       [(list _ tname x)
        (ast-prim src #f head
                  (list (make-prim-type (parse-type-in c tname))
                        (parse-expr c x src)))]
       [_ (bad (format "bad ~a" head))])]
    [(object-as-layout layout-as-object)
     (match e
       [(list _ x tname)
        (ast-prim src #f head
                  (list (parse-expr c x src)
                        (make-prim-type (parse-type-in c tname))))]
       [_ (bad (format "bad ~a" head))])]
    [(asm) (parse-asm c s src)]
    [(define-var define-fun)
     (reject-user-internal-define! s 'rt-parse)]
    [(lambda)
     (rt-fail 'rt-parse "definition not allowed here: " (stx->datum s) src)]
    [else
     (cond
       [(and (identifier? (car e))
             (resolve-function-head? (car e) c))
        (define-values (key _label fd) (resolve-function (car e) c))
        (define rands
          (for/list ([a (in-list (cdr e))]) (parse-expr c a src)))
        (define bd (lookup-boundary-decl c key))
        ;; Calls inside the rt world to a boundary-exported function omit its
        ;; compiler-synthesized hidden boundary-state argument.  Forward the
        ;; caller's implicit `bstate` when present, otherwise pass 0 (leaf
        ;; callees ignore it).
        (define rands*
          (if (and bd
                   (= (length rands)
                      (sub1 (length (fun-decl-param-types fd)))))
              (append rands
                      (list
                       (if (pctx-bstate-key c)
                           (ast-var src #f (pctx-bstate-key c))
                           (ast-literal src #f 0))))
              rands))
        (ast-call src (fun-decl-ret fd) key rands*)]
       [(and (identifier? (car e)) (bound-nonfunction? (car e) c))
        (rt-fail 'rt-parse
                 (format "not a function: ~a" (stx->datum (car e)))
                 (stx->datum s) src)]
       [(prim-name? head)
        (define ar (prim-arity head))
        (when ar
          (unless (prim-arity-ok? (length (cdr e)) ar)
            (bad (format "~a expects ~a argument(s), got ~a"
                         head (prim-arity-label ar) (length (cdr e))))))
        (ast-prim src #f head
                  (for/list ([a (in-list (cdr e))]) (parse-expr c a src)))]
       [else (bad (format "unknown function or primitive: ~a" head))])]))

(define (bound-nonfunction? id c)
  (define b (resolve (pctx-world c) id phase-runtime 'value
                     (lambda (_p _s _n) #f)))
  (and (binding? b)
       (let ([p (binding-payload b)])
         (and (rt-binding? p)
              (not (rt-procedure-binding? p))))))

(define (resolve-function-head? id c)
  (define b (resolve (pctx-world c) id phase-runtime 'value
                    (lambda (_p _s _n) #f)))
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
    [(and (pair? (stx-e s)) (memq (syntax-head-symbol s) place-prims))
     (define e (syntax-list-elements s))
     (case (syntax-head-symbol s)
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
