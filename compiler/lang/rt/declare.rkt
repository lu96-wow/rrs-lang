#lang racket/base

;; rt declaration pass.
;;
;; Input: one expanded macro-module (language-facing syntax) plus optional
;; imported value/type bindings.  Output: printable `rt-declarations` data.
;;
;; Rules:
;;   * module-level names are letrec: all function/type/global names are
;;     installed before bodies are parsed;
;;   * value and type spaces are separate;
;;   * duplicate definitions are errors unless wrapped in `replace`;
;;   * function labels are deterministic `(path name)` chains;
;;   * struct/layout-struct are nominal types with explicit layout data.

(provide
 declare-rt-module
 module-entry-function
 parse-type-syntax
 normalize-rt-module-forms
 form-function-header
 form-variable-decl)

(require racket/list
         racket/match
         "../../common/api.rkt"
         "../../common/module-spec.rkt"
         "../../macro/model.rkt"
         "datum.rkt"
         "types.rkt"
         "names.rkt"
         "errors.rkt")

;; ---------------------------------------------------------------------------
;; syntax utilities

(define (els s) (and (stx? s) (syntax-list-elements s)))

(define (head-name s)
  (define e (els s))
  (and e (identifier? (car e)) (stx-e (car e))))

(define (formal-shape? f)
  (match (els f)
    [(list _ v) (identifier? v)]
    [_ #f]))

(define (normalize-lambda-ptr-form f)
  (define e (els f))
  (if (and e (eq? (stx-e (car e)) 'lambda-ptr)
           (= 3 (length e))
           (identifier? (cadr e))
           (identifier? (caddr e)))
      (let* ([loc (stx-srcloc f)]
             [scopes (stx-scopes f)]
             [name (cadr e)]
             [target (caddr e)]
             [head (datum->syntax f 'lambda-ptr)]
             [type-form (stx (cons head (list target)) scopes loc (stx-props f))]
             [init-form type-form]
             [binding (make-rt-syntax-list (list type-form name) loc scopes)])
        (make-rt-syntax-list
         (list (datum->syntax f 'define-var) binding init-form)
         loc scopes))
      f))

(define (normalize-rt-module-forms forms)
  (for/list ([f (in-list forms)]) (normalize-lambda-ptr-form (strip-replace f))))

;; ---------------------------------------------------------------------------
;; form classification

;; Returns (fun-header name-id formals ret body) or #f.
;; formals are syntax list elements `(type name)`.
(define (form-function-header f)
  (define e (els f))
  (define (mk name-id formals ret body)
    (list 'header name-id formals ret body))
  (case (head-name f)
    [(define-fun)
     (when (and (>= (length e) 4) (identifier? (cadr e))
                (list? (els (caddr e)))
                (andmap formal-shape? (els (caddr e))))
       (mk (cadr e) (els (caddr e)) (cadddr e) (cddddr e)))]
    [(define)
     (match e
       [(list _ target rest ...)
        (cond
          [(identifier? target)
           (match rest
             [(list lam)
              (define le (els lam))
              (when (and le (eq? (stx-e (car le)) 'lambda) (>= (length le) 4)
                         (list? (els (cadr le)))
                         (andmap formal-shape? (els (cadr le))))
                (mk target (els (cadr le)) (caddr le) (cdddr le)))]
             [_ #f])]
          [else
           (define te (els target))
           (when (and te (identifier? (car te))
                      (andmap formal-shape? (cdr te))
                      (pair? rest))
             (mk (car te) (cdr te) (car rest) (cdr rest)))])]
       [_ #f])]
    [else #f]))

;; Returns (kind name-id type-syntax init-syntax) where kind is `define-var`.
(define (form-variable-decl f)
  (case (head-name f)
    [(define-var)
     (define e (els f))
     (match e
       [(list _ bform init ...)
        (match (els bform)
          [(list t name) (and (identifier? name)
                              (list 'var name t (and (pair? init) (car init))))]
          [_ #f])]
       [_ #f])]
    [(define)
     (define e (els f))
     (match e
       [(list _ target rest ...)
        (cond
          [(identifier? target) #f]
          [else
           (define te (els target))
           (cond
             [(and te (= 2 (length te)) (identifier? (cadr te)))
              (list 'var (cadr te) (car te) (and (pair? rest) (car rest)))]
             [else #f])])]
       [_ #f])]
    [(lambda-ptr)
     (define e (els f))
     (and e (= 3 (length e)) (identifier? (cadr e)) (identifier? (caddr e))
          (let ([target (caddr e)])
            (list 'var (cadr e)
                  (datum->syntax f (list 'lambda-ptr target))
                  (datum->syntax f (list 'lambda-ptr target)))))]
    [else #f]))

(define (type-form? f)
  (memq (head-name f) '(struct layout-struct)))

(define (protocol-form? f)
  (memq (head-name f) '(require provide replace layout-bind bind-rt-entry)))

;; ---------------------------------------------------------------------------
;; hname / binding helpers

(define (install-binding! scopes space name payload hname replace? src form)
  (with-handlers ([exn:fail?
                   (lambda (e)
                     (rt-fail 'rt-declare
                              (format "duplicate ~a binding: ~a"
                                      space name)
                              (stx->datum form) src))])
    (add-binding! scopes space name
                  (make-binding 'variable payload hname)
                  phase-runtime replace?)))

(define (new-module-hname space path name id base-scope defined-table)
  (define base-stx (stx name base-scope #f (hash)))
  (define defined-sym (choose-defined-sym id base-stx defined-table))
  (make-module-hname space path phase-runtime defined-sym name))

(define (fun-label path name)
  (append (if (symbol? path) (list path) path) (list name)))

;; ---------------------------------------------------------------------------
;; type form dependency scanning

(define (type-expr-identifier-deps t)
  (cond
    [(identifier? t) (list t)]
    [(and (stx? t) (pair? (stx-e t)))
     (define e (els t))
     (case (and e (stx-e (car e)))
       [(array) (match e [(list _ elem _) (type-expr-identifier-deps elem)] [_ '()])]
       [(ptr) (match e [(list _ target) (type-expr-identifier-deps target)] [_ '()])]
       [(lambda-ptr) '()]
       [else '()])]
    [else '()]))

(define (type-form-deps f)
  (define e (els f))
  (case (and e (stx-e (car e)))
    [(struct)
     (define fields (els (caddr e)))
     (append* (for/list ([fld (in-list fields)])
                (match (els fld)
                  [(list _ ftype) (type-expr-identifier-deps ftype)]
                  [_ '()])))]
    [(layout-struct)
     (define opts (cddr e))
     (define fields-form
       (findf (lambda (o)
                (define oe (els o))
                (and oe (list? (stx-e (car oe)))))
              opts))
     (append* (for/list ([fld (in-list (or (els fields-form) '()))])
                (match (els fld)
                  [(list _ ftype _) (type-expr-identifier-deps ftype)]
                  [_ '()]))) ]
    [else '()]))

;; ---------------------------------------------------------------------------
;; declaration entry

(define (declare-rt-module macro-module #:imports [imports '()])
  (with-rt-diagnostics
   (lambda ()
     (define path (macro-module-path macro-module))
     (define module-scope (macro-module-scope macro-module))
     (define raw-forms (macro-module-syntax macro-module))
     (define forms (normalize-rt-module-forms raw-forms))
     (define src-of (lambda (f) (syntax-src f)))

     ;; 0) install imported bindings (name space payload decls are supplied by
     ;; the caller; the current implementation is used by declare-program or
     ;; single-module tests).
     (for ([imp (in-list imports)])
       (define name (car imp))
       (define space (cadr imp))
       (define hname (caddr imp))
       (define payload (cadddr imp))
       (install-binding! module-scope space name payload hname #f #f 'import))

     ;; 1) collect headers in source order
     (define fun-headers '())
     (define var-decls '())
     (define type-forms '())
     (define provide-forms '())
     (for ([f (in-list forms)])
       (cond
         [(protocol-form? f)
          (when (eq? (head-name f) 'provide)
            (set! provide-forms (append provide-forms (list f))))]
         [(type-form? f) (set! type-forms (append type-forms (list f)))]
         [(form-function-header f) => (lambda (h) (set! fun-headers (append fun-headers (list (cons h f)))))]
         [(form-variable-decl f) => (lambda (v) (set! var-decls (append var-decls (list (cons v f)))))]
         [else
          (rt-fail 'rt-declare
                   (format "unsupported module-level form: ~a"
                           (stx->datum f))
                   (stx->datum f) (src-of f))]))

     ;; 2) assign function identities/labels and install value bindings
     (define value-defined-table (make-hash))
     (define fun-by-key (make-hash))
     (define fun-headers*
       (for/list ([pair (in-list fun-headers)])
         (define h (car pair))
         (define form (cdr pair))
         (match-define (list 'header name-id formals ret body) h)
         (define name (stx-e name-id))
         (define hn (new-module-hname 'value path name name-id module-scope
                                      value-defined-table))
         (define key (hname->datum hn))
         (define label (fun-label path name))
         (install-binding! (stx-scopes name-id) 'value name
                           (make-rt-binding 'procedure key #f)
                           hn #f (src-of form) form)
         (define rec (list key label name name-id formals ret body form))
         (hash-set! fun-by-key key rec)
         rec))

     ;; 3) assign type names and install type placeholders
     (define type-defined-table (make-hash))
     (define type-env (make-hash))       ; key -> type
     (define structs '())
     (define type-entries
       (for/list ([f (in-list type-forms)])
         (define name-id (cadr (els f)))
         (unless (identifier? name-id)
           (rt-fail 'rt-declare "type name must be an identifier"
                    (stx->datum f) (src-of f)))
         (define name (stx-e name-id))
         (define hn (new-module-hname 'type path name name-id module-scope
                                      type-defined-table))
         (define key (hname->datum hn))
         (install-binding! (stx-scopes name-id) 'type name
                           (make-rt-binding 'type-ref key #f)
                           hn #f (src-of f) f)
         (list name-id name key hn f)))

     ;; 4) parse type forms in dependency order
     (define (lookup-type-key id)
       (define b (resolve id phase-runtime 'type (lambda (_p _s _n) #f)))
       (cond
         [(eq? b 'ambiguous)
          (rt-fail 'rt-declare "ambiguous type name" (stx->datum id) (src-of id))]
         [(binding? b)
          (define p (binding-payload b))
          (cond
            [(rt-type-ref-binding? p) (rt-binding-key p)]
            [(rt-type-binding? p) (rt-binding-key p)]
            [else (hname->datum (binding-hname b))])]
         [else #f]))

     (define (parse-type-expr-syntax t)
       (parse-type-syntax t lookup-type-key type-env fun-by-key))

     (define (type-dep-ready? dep)
       (or (builtin-type-name? (stx-e dep))
           (and (lookup-type-key dep)
                (hash-has-key? type-env (lookup-type-key dep)))))

     (define pending type-entries)
     (let loop ([pending pending])
       (unless (null? pending)
         (define-values (ready rest)
           (partition
            (lambda (entry)
              (define f (list-ref entry 4))
              (for/and ([d (in-list (type-form-deps f))])
                (type-dep-ready? d)))
            pending))
         (when (null? ready)
           (rt-fail 'rt-declare
                    (format "unresolved or recursive type declarations: ~a"
                            (map cadr pending))
                    (map (lambda (e) (stx->datum (list-ref e 4))) pending)))
         (for ([entry (in-list ready)])
           (define name-id (list-ref entry 0))
           (define name (list-ref entry 1))
           (define key (list-ref entry 2))
           (define f (list-ref entry 4))
           (define-values (t sd)
             (parse-struct-form f name key lookup-type-key type-env
                                fun-by-key structs))
           (hash-set! type-env key t)
           (set! structs (append structs (list sd))))
         (loop rest)))

     (define types
       (for/list ([entry (in-list type-entries)])
         (define key (list-ref entry 2))
         (make-type-decl key (list-ref entry 1) (hash-ref type-env key))))

     ;; 5) function signatures
     (define fun-decls
       (for/list ([rec (in-list fun-headers*)])
         (match-define (list key label name name-id formals ret body form) rec)
         (define formal-types
           (for/list ([fm (in-list formals)])
             (match (els fm)
               [(list t v)
                (unless (identifier? v)
                  (rt-fail 'rt-declare "formal name must be an identifier"
                           (stx->datum fm) (src-of fm)))
                (parse-type-expr-syntax t)]
               [_ (rt-fail 'rt-declare "bad formal" (stx->datum fm) (src-of fm))])))
         (define ret-t (parse-type-expr-syntax ret))
         (define fd (make-fun-decl key label ret-t formal-types))
         (hash-set! fun-by-key key (list key label name name-id formals ret body form fd))
         fd))

     ;; 6) module variables (globals)
     (define global-decls
       (for/list ([pair (in-list var-decls)])
         (define v (car pair))
         (define form (cdr pair))
         (match-define (list 'var name-id type-syn init-syn) v)
         (define name (stx-e name-id))
         (define t (parse-type-expr-syntax type-syn))
         (define hn (new-module-hname 'value path name name-id module-scope
                                      value-defined-table))
         (define key (hname->datum hn))
         (install-binding! (stx-scopes name-id) 'value name
                           (make-rt-binding 'value key t)
                           hn #f (src-of form) form)
         (make-global-decl key (fun-label path name) t)))

     ;; 7) provide projection
     (define exports
       (resolve-provides provide-forms fun-by-key global-decls type-entries))

     (values
      (make-rt-declarations path fun-decls global-decls structs types exports '())
      '()))))

;; ---------------------------------------------------------------------------
;; type expression parser

(define (parse-type-syntax form lookup-type-key type-env fun-by-key)
  (define src (syntax-src form))
  (cond
    [(identifier? form)
     (define name (stx-e form))
     (cond
       [(assq name builtin-type-table) => cdr]
       [else
        (define key (lookup-type-key form))
        (cond
          [(and key (hash-has-key? type-env key)) (hash-ref type-env key)]
          [else
           (rt-fail 'rt-declare (format "unknown type: ~a" name)
                    (stx->datum form) src)])])]
    [(pair? (stx-e form))
     (define e (els form))
     (define head (and e (identifier? (car e)) (stx-e (car e))))
     (case head
       [(array)
        (match e
          [(list _ elem n)
           (define n* (stx-e n))
           (unless (exact-nonnegative-integer? n*)
             (rt-fail 'rt-declare "array length must be a literal nonnegative integer"
                      (stx->datum n) (syntax-src n)))
           (make-array (parse-type-syntax elem lookup-type-key type-env fun-by-key) n*)]
          [_ (rt-fail 'rt-declare "bad array type" (stx->datum form) src)])]
       [(ptr)
        (match e
          [(list _ target)
           (make-ptr (parse-type-syntax target lookup-type-key type-env fun-by-key))]
          [_ (rt-fail 'rt-declare "bad ptr type" (stx->datum form) src)])]
       [(lambda-ptr)
        (match e
          [(list _ fname)
           (unless (identifier? fname)
             (rt-fail 'rt-declare "lambda-ptr target must be a function name"
                      (stx->datum fname) (syntax-src fname)))
           (define b (resolve fname phase-runtime 'value (lambda (_p _s _n) #f)))
           (define payload (and (binding? b) (binding-payload b)))
           (unless (and payload (rt-procedure-binding? payload))
             (rt-fail 'rt-declare
                      (format "lambda-ptr target is not a function: ~a"
                              (stx->datum fname))
                      (stx->datum form) src))
           (define key (rt-binding-key payload))
           (define rec (hash-ref fun-by-key key #f))
           (define label (and rec (cadr rec)))
           (unless label
             (rt-fail 'rt-declare "lambda-ptr target is not a known function"
                      (stx->datum form) src))
           (list 'lambda-ptr label)]
          [_ (rt-fail 'rt-declare "bad lambda-ptr type" (stx->datum form) src)])]
       [else (rt-fail 'rt-declare "bad type expression" (stx->datum form) src)])]
    [else (rt-fail 'rt-declare "bad type expression" (stx->datum form) src)]))

;; ---------------------------------------------------------------------------
;; struct declarations

(define (parse-struct-form f name key lookup-type-key type-env
                           fun-by-key structs)
  (define e (els f))
  (define src (syntax-src f))
  (case (stx-e (car e))
    [(struct)
     (define fields-syn (els (caddr e)))
     (define fields
       (for/list ([fld (in-list fields-syn)])
         (match (els fld)
           [(list fname ftype)
            (unless (identifier? fname)
              (rt-fail 'rt-declare "field name must be an identifier"
                       (stx->datum fname) (syntax-src fname)))
            (list (make-field-key fname)
                  (parse-type-syntax ftype lookup-type-key type-env fun-by-key))]
           [_ (rt-fail 'rt-declare "struct field must be (name type)"
                       (stx->datum fld) (syntax-src fld) )])))
     (check-duplicate-fields! fields f src)
     (define-values (laid size align)
       (auto-layout fields structs))
     (define t (list 'struct key))
     (values t (make-struct-decl key size align laid))]
    [(layout-struct)
     (define opts (cddr e))
     (define size-opt (findf (lambda (o) (eq? (head-name o) 'size)) opts))
     (define align-opt (findf (lambda (o) (eq? (head-name o) 'align)) opts))
     (define fields-form
       (findf (lambda (o)
                (define oe (els o))
                (and oe (list? (stx-e (car oe)))))
              opts))
     (unless (and size-opt align-opt fields-form)
       (rt-fail 'rt-declare "layout-struct needs (size n) (align n) and fields"
                (stx->datum f) src))
     (define size (stx-e (cadr (els size-opt))))
     (define align (stx-e (cadr (els align-opt))))
     (define fields
       (for/list ([fld (in-list (els fields-form))])
         (match (els fld)
           [(list fname ftype off)
            (unless (and (identifier? fname) (exact-nonnegative-integer? (stx-e off)))
              (rt-fail 'rt-declare "layout field must be (name type offset)"
                       (stx->datum fld) (syntax-src fld)))
            (list (make-field-key fname)
                  (parse-type-syntax ftype lookup-type-key type-env fun-by-key)
                  (stx-e off))]
           [_ (rt-fail 'rt-declare "layout field must be (name type offset)"
                       (stx->datum fld) (syntax-src fld))])))
     (check-duplicate-fields! fields f src)
     (define laid
       (for/list ([fld (in-list fields)])
         (define ft (cadr fld))
         (define a (type-align ft structs))
         (define off (caddr fld))
         (unless (zero? (modulo off a))
           (rt-fail 'rt-declare "layout field offset is not aligned"
                    (stx->datum f) src))
         (list (car fld) off ft)))
     (define end (for/fold ([m 0]) ([fld (in-list laid)])
                   (max m (+ (list-ref fld 1)
                             (type-size (list-ref fld 2) structs)))))
     ;; Explicit layout fields must not overlap each other.
     (let ([sorted (sort laid < #:key cadr)])
       (let loop ([fs sorted] [prev-end 0])
         (when (pair? fs)
           (define fld (car fs))
           (define off (cadr fld))
           (define fsize (type-size (caddr fld) structs))
           (when (< off prev-end)
             (rt-fail 'rt-declare "layout-struct fields overlap"
                      (stx->datum f) src))
           (loop (cdr fs) (+ off fsize)))))
     (unless (and (exact-positive-integer? size) (exact-positive-integer? align)
                  (>= align (apply max 1 (map (lambda (x) (type-align (caddr x) structs)) laid)))
                  (<= end size))
       (rt-fail 'rt-declare "invalid layout-struct size/align/fields"
                (stx->datum f) src))
     (define t (list 'struct key))
     (values t (make-struct-decl key size align laid))]
    [else (rt-fail 'rt-declare "bad struct form" (stx->datum f) src)]))

(define (check-duplicate-fields! fields form src)
  (define seen (make-hash))
  (for ([fld (in-list fields)])
    (define k (car fld))
    (when (hash-has-key? seen k)
      (rt-fail 'rt-declare "duplicate field name" (stx->datum form) src))
    (hash-set! seen k #t)))

(define (auto-layout fields structs)
  (define-values (laid end max-align)
    (for/fold ([out '()] [cur 0] [align 1]) ([fld (in-list fields)])
      (define ft (cadr fld))
      (define a (max 1 (type-align ft structs)))
      (define off (let ([r (modulo cur a)])
                    (if (zero? r) cur (+ cur (- a r)))))
      (values (append out (list (list (car fld) off ft)))
              (+ off (type-size ft structs))
              (max align a))))
  (define size (let ([r (modulo end max-align)])
                 (if (zero? r) end (+ end (- max-align r)))))
  (values laid size max-align))

;; ---------------------------------------------------------------------------
;; provide resolution

(define (resolve-provides provide-forms fun-by-key global-decls type-entries)
  ;; Deterministic declaration list: functions in source order, then globals,
  ;; then types.  (fun-by-key records are in source order as a hash; keep a
  ;; sorted list by label for stable all-defined-out.)
  (define fun-defs
    (for/list ([rec (in-list (sort (hash-values fun-by-key)
                                   string<?
                                   #:key (lambda (r) (format "~s" (cadr r)))))]
               #:when (list? rec)
               #:when (>= (length rec) 9))
      (list (caddr rec) 'value (car rec))))
  (define global-defs
    (for/list ([g (in-list global-decls)])
      (list (key-name-of-global g) 'value (global-decl-key g))))
  (define type-defs
    (for/list ([e (in-list type-entries)])
      (list (cadr e) 'type (caddr e))))
  (define defs (append fun-defs global-defs type-defs))
  (define by-name (make-hash))
  (for ([d (in-list defs)])
    (hash-set! by-name (cons (cadr d) (car d)) d))
  (define (lookup space name)
    (hash-ref by-name (cons space name) #f))
  (define (lookup-bare name)
    (filter (lambda (d) (eq? (car d) name)) defs))
  (define (expand-provide-name name space)
    (cond
      [(eq? space 'value)
       (define d (lookup 'value name))
       (if d
           (list (make-export-decl name 'value (caddr d)))
           (rt-fail 'rt-declare (format "undefined value export: ~a" name) name))]
      [(eq? space 'type)
       (define d (lookup 'type name))
       (if d
           (list (make-export-decl name 'type (caddr d)))
           (rt-fail 'rt-declare (format "undefined type export: ~a" name) name))]
      [else
       (define ds (lookup-bare name))
       (if (pair? ds)
           (for/list ([d (in-list ds)])
             (make-export-decl name (cadr d) (caddr d)))
           (rt-fail 'rt-declare (format "undefined export: ~a" name) name))]))
  (define (resolve-spec spec)
    (cond
      [(provide-name? spec)
       (define id (provide-name-id spec))
       (define name (if (stx? id) (stx->datum id) id))
       (expand-provide-name name (provide-name-space spec))]
      [(provide-all-defined? spec)
       (for/list ([d (in-list defs)])
         (make-export-decl (car d) (cadr d) (caddr d)))]
      [(provide-all-from? spec) '()]
      [(provide-rename? spec)
       (append*
        (for/list ([pr (in-list (provide-rename-pairs spec))])
          (define new-id (cadr pr))
          (define new-name (stx->datum new-id))
          (define old-spec (car pr))
          (define old-exports
            (cond
              [(provide-name? old-spec)
               (define id (provide-name-id old-spec))
               (define n (if (stx? id) (stx->datum id) id))
               (expand-provide-name n (provide-name-space old-spec))]
              [else (resolve-spec old-spec)]))
          (for/list ([e (in-list old-exports)])
            (make-export-decl new-name (export-decl-space e) (export-decl-key e)))))]
      [(provide-prefix? spec)
       (define p (symbol->string (provide-prefix-prefix spec)))
       (for/list ([e (in-list (append* (map resolve-spec (provide-prefix-specs spec))))])
         (make-export-decl
          (string->symbol (string-append p (symbol->string (export-decl-name e))))
          (export-decl-space e) (export-decl-key e)))]
      [(provide-except? spec)
       (define inner (resolve-spec (provide-except-inner spec)))
       (define drop
         (map (lambda (n)
                (cons (name-spec-space n) (name-spec-name n)))
              (provide-except-names spec)))
       (filter (lambda (e)
                 (not (for/or ([d (in-list drop)])
                        (and (eq? (cdr d) (export-decl-name e))
                             (or (not (car d))
                                 (eq? (car d) (export-decl-space e)))))))
               inner)]
      [(provide-for-phase? spec)
       (if (phase=? (provide-for-phase-phase spec) phase-runtime)
           (append* (map resolve-spec (provide-for-phase-specs spec)))
           '())]
      [else '()]))
  (append*
   (for/list ([pf (in-list provide-forms)])
     (append*
      (for/list ([spec (in-list (parse-provide-form pf))])
        (resolve-spec spec))))))

(define (key-name-of-global g)
  (define k (global-decl-key g))
  (cond
    [(and (pair? k) (eq? (car k) 'module-ref)) (list-ref k 3)]
    [(symbol? k) k]
    [else (last k)]))

;; The entry function is the first function declaration of the entry module.
(define (module-entry-function decls entry-module)
  (and entry-module
       (entry-module? entry-module)
       (equal? (entry-module-path entry-module) (rt-declarations-path decls))
       (let ([funs (rt-declarations-funs decls)])
         (and (pair? funs)
              (let ([fd (car funs)])
                (make-entry-function (fun-decl-key fd)
                                     (fun-decl-label fd)))))))
