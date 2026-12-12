#lang racket/base
(require "../../types/api.rkt")

;; rt language consumer, phase 1: declarations and signatures.
;;
;; Input is the expanded syntax stream from next/syntax.  This pass does not
;; expand macros and does not type-check bodies.  It establishes module-level
;; names (value/type) and parses type expressions so downstream consumers can
;; build value/type signatures.

(provide (struct-out var-binding)
         (struct-out fun-info)
         (struct-out rt-var-decl)
         (struct-out rt-fun-decl)
         (struct-out rt-declarations)
         declare-rt-module
         normalize-rt-forms
         normalize-lambda-ptr-form
         parse-type-expr)

(require racket/list
         racket/match
         "../../common/api.rkt"
         "../../frontend/api.rkt"
         "names.rkt")

(struct var-binding (key type) #:transparent)
(struct fun-info (key formals ret label) #:transparent) ; formals : (list (type key name)); label : code label chain
(struct fun-header (name-id formals ret body form key label) #:mutable)

(struct rt-var-decl (form name binding init-form) #:transparent)
(struct rt-fun-decl (form name info body) #:transparent)

(struct rt-declarations
  (path types structs funs globals decls
        fun-by-hname global-by-hname type-by-hname)
  #:transparent)

(define (errorf fmt . args) (apply error 'rt-declare fmt args))

(define (module-value-hname id)
  (define h (resolve-value-hname id))
  (cond [(eq? h 'ambiguous) (errorf "ambiguous module-level name: ~a" (stx-e id))]
        [else h]))

;; ---------------------------------------------------------------------------
;; syntax helpers

(define (els s) (syntax-list-elements s))

(define (head-name s)
  (define e (els s))
  (and e (identifier? (car e)) (stx-e (car e))))

(define (formal-els f) (syntax-list-elements f))

(define (formal-shape? f)
  (match (formal-els f)
    [(list _ name) (identifier? name)]
    [_ #f]))

(define (path-list p) (if (symbol? p) (list p) p))

;; Surface `(lambda-ptr <name> <function>)` is sugar for a typed variable:
;;
;;   (define-var ((lambda-ptr <function>) <name>) (lambda-ptr <function>))
;;
;; Normalize before declare/binders so the existing define-var path handles
;; scopes, definite assignment and lowering.
(define (normalize-lambda-ptr-form f)
  (define e (syntax-list-elements f))
  (if (and e
           (eq? (stx-e (car e)) 'lambda-ptr)
           (= 3 (length e))
           (identifier? (cadr e))
           (identifier? (caddr e)))
      (let* ([loc (stx-srcloc f)]
             [scopes (stx-scopes f)]
             [name (cadr e)]
             [target (caddr e)]
             [type-form (make-form-syntax 'lambda-ptr loc scopes (list target))]
             [init-form (make-form-syntax 'lambda-ptr loc scopes (list target))]
             [binding (make-syntax-list (list type-form name) loc scopes)])
        (make-form-syntax 'define-var loc scopes (list binding init-form)))
      f))

(define (normalize-rt-forms forms)
  (for/list ([f (in-list forms)]) (normalize-lambda-ptr-form f)))

;; ---------------------------------------------------------------------------
;; declaration entry

;; Function header extraction is shared by pre-binding and the declaration loop.
;; It recognizes the three supported surface function shapes:
;;   (define-fun f ((τ x) ...) τ body ...)
;;   (define (f (τ x) ...) τ body ...)
;;   (define f (lambda ((τ x) ...) τ body ...))
(define (function-header-of-form f)
  (define e (els f))
  (define (mk name-id formals ret body)
    (fun-header name-id formals ret body f #f #f))
  (case (head-name f)
    [(define-fun)
     (unless (and (>= (length e) 4) (identifier? (cadr e)))
       (errorf "bad define-fun: ~a" (stx->datum f)))
     (define formals (syntax-list-elements (caddr e)))
     (unless (and formals (andmap formal-shape? formals))
       (errorf "define-fun: formals must be ((τ x) ...): ~a" (stx->datum f)))
     (mk (cadr e) formals (cadddr e) (cddddr e))]
    [(define)
     (match e
       [(list _ target rest ...)
        (cond
          [(identifier? target)
           (match rest
             [(list lam)
              (define le (els lam))
              (unless (and le (eq? (stx-e (car le)) 'lambda) (>= (length le) 4))
                (errorf "define: expected (define f (lambda ((τ x) ...) τ body ...)): ~a"
                        (stx->datum f)))
              (define formals (syntax-list-elements (cadr le)))
              (unless (and formals (andmap formal-shape? formals))
                (errorf "define: lambda formals must be ((τ x) ...): ~a" (stx->datum f)))
              (mk target formals (caddr le) (cdddr le))]
             [_ #f])]
          [else
           (define te (els target))
           (cond
             [(and te (identifier? (car te))
                   (andmap formal-shape? (cdr te))
                   (pair? rest))
              (mk (car te) (cdr te) (car rest) (cdr rest))]
             [else #f])])]
       [_ #f])]
    [else #f]))

;; imports : hash name -> (cons 'variable var-binding) | (cons 'procedure fun-info)
(define (declare-rt-module path forms
                           #:imports [imports (hash)]
                           #:type-imports [type-imports (hash)])
  (define forms* (normalize-rt-forms forms))
  (define types (make-type-env))
  (define funs (make-hash))                 ; spelling -> fun-info (compat/display)
  (define globals (make-hash))              ; spelling -> var-binding (compat/display)
  (define fun-by-hname (make-hash))
  (define global-by-hname (make-hash))
  (define type-by-hname (make-hash))
  (define module-scopes
    (if (pair? forms*) (stx-scopes (car forms*)) empty-scope-set))

  (define (install-import-binding! name space b)
    (unless (scope-set-empty? module-scopes)
      (add-binding! module-scopes space name b 0)))

  (for ([(name t) (in-hash type-imports)])
    (type-env-add! types name t)
    (define h (type-hname (type-labels t) name))
    (hash-set! type-by-hname h t)
    (install-import-binding! name 'type (make-binding 'variable t h)))
  (for ([(name entry) (in-hash imports)])
    (case (car entry)
      [(variable)
       (define vb (cdr entry))
       (define h (value-hname (var-binding-key vb) name))
       (hash-set! globals name vb)
       (hash-set! global-by-hname h vb)
       (install-import-binding! name 'value
                                (make-binding 'variable (var-binding-key vb) h))]
      [(procedure)
       (define info (cdr entry))
       (define h (value-hname (fun-info-key info) name))
       (hash-set! funs name info)
       (hash-set! fun-by-hname h info)
       (install-import-binding! name 'value
                                (make-binding 'variable (fun-info-key info) h))]
      [else (errorf "bad import entry for ~a" name)]))

  ;; Pre-bind all module-level function names/labels before parsing any type.
  ;; Signatures are resolved after struct types; lambda-ptr types only need the
  ;; target label, so mutually recursive signatures are finite and source-order
  ;; independent.
  (define header-list-rev '())
  (define headers (make-hash))              ; hname -> fun-header
  (for ([f (in-list forms*)])
    (define h (function-header-of-form f))
    (when h
      (define name-id (fun-header-name-id h))
      (define name (stx-e name-id))
      (define key (make-key name))
      (define hn (value-hname key name))
      (set-fun-header-key! h key)
      (set-fun-header-label! h (append (path-list path) (list name)))
      ;; Install the letrec binding now so later forms (and macro-introduced
      ;; identifiers with the same spelling) resolve to this exact key.
      (add-binding! (stx-scopes name-id) 'value name
                    (make-binding 'variable key hn) 0)
      (hash-set! headers hn h)
      ;; Placeholder: parse-type-expr only uses the target label.
      (define placeholder
        (fun-info (fun-header-key h) '() void-type (fun-header-label h)))
      (hash-set! funs name placeholder)
      (hash-set! fun-by-hname hn placeholder)
      (set! header-list-rev (cons h header-list-rev))))
  (define header-list (reverse header-list-rev))

  ;; 1) types: pre-bind all names, then parse in dependency order.
  (define type-forms
    (for/list ([f (in-list forms*)]
               #:when (memq (head-name f) '(struct layout-struct)))
      f))
  (define label-used (make-hash))
  (define (fresh-type-labels name)
    (define n (hash-ref label-used name 0))
    (hash-set! label-used name (add1 n))
    (define text (if (zero? n)
                     (symbol->string name)
                     (format "~a.~a" name n)))
    (append (if (symbol? path) (list path) path)
            (list (string->symbol text))))
  (define type-entries
    (for/list ([f (in-list type-forms)])
      (define name-id (type-form-name-id f))
      (unless (identifier? name-id)
        (errorf "type name must be an identifier: ~a" (stx->datum f)))
      (define name (stx-e name-id))
      (define labels (fresh-type-labels name))
      (define h (make-hname 'type (make-label-chain labels) name))
      (add-binding! (stx-scopes name-id) 'type name
                    (make-binding 'variable #f h) 0)
      (list name-id name h f labels)))
  (define structs
    (resolve-type-forms types type-entries path funs type-by-hname))

  ;; 2) resolve function signatures in source order.
  (for ([h (in-list header-list)])
    (define name (stx-e (fun-header-name-id h)))
    (define fmls
      (for/list ([f (in-list (fun-header-formals h))])
        (match (formal-els f)
          [(list t v)
           (unless (identifier? v) (errorf "formal name must be an identifier: ~a" (stx->datum v)))
           (list (parse-type-expr types t #:funs funs
                                     #:type-by-hname type-by-hname
                                     #:fun-by-hname fun-by-hname)
                 (make-key (stx-e v))
                 (stx-e v))]
          [_ (errorf "bad formal: ~a" (stx->datum f))])))
    (define info (fun-info (fun-header-key h) fmls
                           (parse-type-expr types (fun-header-ret h) #:funs funs
                                 #:type-by-hname type-by-hname
                                 #:fun-by-hname fun-by-hname)
                           (fun-header-label h)))
    (define hn (value-hname (fun-header-key h) name))
    (hash-set! funs name info)
    (hash-set! fun-by-hname hn info))

  ;; 3) value declarations in source order.  Function bodies are emitted with
  ;; their pre-resolved signature; variables use the now-complete function table.
  (define decls-rev '())
  (define (declare-var! form name-id type-syn init-syn)
    (define name (stx-e name-id))
    (define t (parse-type-expr types type-syn #:funs funs
                              #:type-by-hname type-by-hname
                              #:fun-by-hname fun-by-hname))
    (define key (make-key name))
    (define hn (value-hname key name))
    (define b (var-binding key t))
    (add-binding! (stx-scopes name-id) 'value name
                  (make-binding 'variable key hn) 0)
    (hash-set! globals name b)
    (hash-set! global-by-hname hn b)
    (set! decls-rev (cons (rt-var-decl form name b init-syn) decls-rev)))
  (define (declare-fun! form h)
    (define name (stx-e (fun-header-name-id h)))
    (define hn (value-hname (fun-header-key h) name))
    (define info (hash-ref fun-by-hname hn))
    ;; Function names were installed during pre-binding (letrec).
    (set! decls-rev (cons (rt-fun-decl form name info (fun-header-body h)) decls-rev)))

  ;; Normalize the surface `define` form.  Core define-var / define-fun are
  ;; handled directly.
  (define (declare-define! form)
    (define e (els form))
    (match e
      [(list _ target rest ...)
       (cond
         [(identifier? target)
          (errorf "define: variable definitions must use (define (τ name) [init]): ~a"
                  (stx->datum form))]
         [else
          (define te (els target))
          (cond
            ;; variable: (define (τ name) [init])
            [(and te (= 2 (length te)) (identifier? (cadr te)))
             (define tname (car te))
             (define ok?
               (with-handlers ([exn:fail? (lambda (_) #f)])
                 (parse-type-expr types tname #:funs funs
                                  #:type-by-hname type-by-hname
                                  #:fun-by-hname fun-by-hname) #t))
             (if ok?
                 (declare-var! form (cadr te) (car te) (and (pair? rest) (car rest)))
                 (errorf "define: ~a is not a declared type name: ~a"
                         tname (stx->datum form)))]
            [else (errorf "bad define: ~a" (stx->datum form))])])]
      [_ (errorf "bad define: ~a" (stx->datum form))]))

  (for ([f (in-list forms*)])
    (define h (function-header-of-form f))
    (define hn (and h (module-value-hname (fun-header-name-id h))))
    (cond
      [(and h hn (hash-ref headers hn #f))
       (declare-fun! f (hash-ref headers hn))]
      [else
       (case (head-name f)
         [(struct layout-struct) (void)]
         [(define-var)
          (define e (els f))
          (unless (and (>= (length e) 2) (pair? (els (cadr e))) (= 2 (length (els (cadr e)))))
            (errorf "bad define-var: ~a" (stx->datum f)))
          (define binding-form (els (cadr e)))
          (declare-var! f (cadr binding-form) (car binding-form)
                        (and (>= (length e) 3) (caddr e)))]
         [(define-fun) (errorf "internal: unregistered function: ~a" (stx->datum f))]
         [(define) (declare-define! f)]
         [else
          (errorf "v1 consumer: unsupported module-level form: ~a" (stx->datum f))])]))

  (rt-declarations path types structs funs globals (reverse decls-rev)
                   fun-by-hname global-by-hname type-by-hname))

;; ---------------------------------------------------------------------------
;; type declarations and layout (adapted from the historical rt scope pass)

(define (type-form-name-id form)
  (define e (els form))
  (and e (cadr e)))

(define (type-entry-name entry) (cadr entry))
(define (type-entry-hname entry) (caddr entry))
(define (type-entry-form entry) (cadddr entry))
(define (type-entry-labels entry) (list-ref entry 4))

(define (type-dep-ready? types d type-by-hname)
  (cond
    [(identifier? d)
     (define b (resolve d 0 'type (lambda (_p _s _n) #f)))
     (cond
       [(eq? b 'ambiguous)
        (errorf "ambiguous type dependency: ~a" (stx-e d))]
       [(binding? b)
        (hash-has-key? type-by-hname (binding-hname b))]
       [else (type-env-has? types (stx-e d))])]
    [(symbol? d) (type-env-has? types d)]
    [else #t]))

(define (resolve-type-forms types entries path funs type-by-hname)
  (define (ready? entry)
    (for/and ([dep (in-list (type-form-deps (type-entry-form entry)))])
      (type-dep-ready? types dep type-by-hname)))
  (define (loop pending)
    (cond
      [(null? pending) (void)]
      [else
       (define-values (ready rest) (partition ready? pending))
       (when (null? ready)
         (errorf "unresolved or recursive type declarations: ~a"
                 (map type-entry-name pending)))
       (for ([entry (in-list ready)])
         (define t (parse-struct-decl types entry path funs type-by-hname))
         (hash-set! type-by-hname (type-entry-hname entry) t)
         (type-env-add! types (type-entry-name entry) t))
       (loop rest)]))
  (loop entries)
  (for/list ([entry entries])
    (or (hash-ref type-by-hname (type-entry-hname entry) #f)
        (errorf "internal: unresolved type ~a" (type-entry-name entry)))))

(define (syntax-head s)
  (define e (els s))
  (and e (stx-e (car e))))

(define (syntax-elements s) (els s))

(define (type-form-deps form)
  (define e (els form))
  (case (and e (stx-e (car e)))
    [(struct)
     (define fields (caddr e))
     (append* (for/list ([f (in-list (syntax-elements fields))])
                (define fe (syntax-elements f))
                (match fe
                  [(list _ ft) (type-expr-deps ft)]
                  [_ (errorf "struct field must be (name type): ~a" (stx->datum f))])))]
    [(layout-struct)
     (define opts (cddr e))
     (define fields-form
       (findf (lambda (o)
                (define oe (syntax-elements o))
                (and oe (or (null? oe) (pair? (stx-e (car oe))))))
              opts))
     (unless fields-form
       (errorf "layout-struct needs a field list: ~a" (stx->datum form)))
     (append* (for/list ([f (in-list (syntax-elements fields-form))])
                (define fe (syntax-elements f))
                (match fe
                  [(list _ ft _) (type-expr-deps ft)]
                  [_ (errorf "layout-struct field must be (name type offset): ~a"
                             (stx->datum f))])))]
    [else '()]))

(define (type-expr-deps t)
  (cond
    [(identifier? t) (list t)]
    [(symbol? t) (list t)]
    [(and (stx? t) (pair? (stx-e t)))
     (define e (els t))
     (case (stx-e (car e))
       [(struct)
        (match e
          [(list _ name) (list name)]
          [_ (errorf "bad struct type: ~a" (stx->datum t))])]
       [(array)
        (match e
          [(list _ elem _) (type-expr-deps elem)]
          [_ (errorf "bad array type: ~a" (stx->datum t))])]
       [(ptr)
        (match e
          [(list _ target) (type-expr-deps target)]
          [_ (errorf "bad ptr type: ~a" (stx->datum t))])]
       [(lambda-ptr) '()]
       [else '()])]
    [(and (pair? t) (eq? (car t) 'struct))
     (match t [(list 'struct name) (list name)] [_ (errorf "bad struct type: ~a" t)])]
    [(and (pair? t) (eq? (car t) 'array))
     (match t [(list 'array elem _) (type-expr-deps elem)] [_ (errorf "bad array type: ~a" t)])]
    [(and (pair? t) (eq? (car t) 'ptr))
     (match t [(list 'ptr target) (type-expr-deps target)] [_ (errorf "bad ptr type: ~a" t)])]
    [(and (pair? t) (eq? (car t) 'lambda-ptr)) '()]
    [else '()]))

(define (check-field-duplicates! fields form)
  (let loop ([seen '()] [fs fields])
    (cond
      [(null? fs) (void)]
      [else
       (define h (car (car fs)))
       (when (ormap (lambda (x) (hname=? x h)) seen)
         (errorf "duplicate field ~a in ~a" (hname-display h) (stx->datum form)))
       (loop (cons h seen) (cdr fs))])))

(define (parse-struct-decl types entry path funs type-by-hname)
  (define form (type-entry-form entry))
  (define name (type-entry-name entry))
  (define labels (type-entry-labels entry))
  (define e (els form))
  (case (stx-e (car e))
    [(struct)
     (define fields-syn (caddr e))
     (define parsed
       (for/list ([f (in-list (syntax-elements fields-syn))])
         (define fe (els f))
         (match fe
           [(list fname ftype)
            (unless (identifier? fname)
              (errorf "field name must be an identifier: ~a" (stx->datum fname)))
            (list (field-hname fname)
                  (parse-type-expr types ftype #:funs funs
                                   #:type-by-hname type-by-hname
                                   #:fun-by-hname #f))]
           [_ (errorf "struct field must be (name type): ~a" (stx->datum f))])))
     (check-field-duplicates! parsed form)
     (auto-layout-struct name parsed labels)]
    [(layout-struct)
     (define opts (cddr e))
     (define size-opt (findf (lambda (o) (and (eq? (syntax-head o) 'size))) opts))
     (define align-opt (findf (lambda (o) (and (eq? (syntax-head o) 'align))) opts))
     (define fields-form
       (findf (lambda (o)
                (define oe (els o))
                (and oe (or (null? oe) (pair? (stx-e (car oe))))))
              opts))
     (unless (and size-opt align-opt fields-form)
       (errorf "layout-struct needs (size n) (align n) and a field list: ~a"
               (stx->datum form)))
     (define size (stx-e (cadr (els size-opt))))
     (define align (stx-e (cadr (els align-opt))))
     (define parsed
       (for/list ([f (in-list (syntax-elements fields-form))])
         (define fe (els f))
         (match fe
           [(list fname ftype off)
            (unless (identifier? fname)
              (errorf "layout field name must be an identifier: ~a"
                      (stx->datum fname)))
            (list (field-hname fname)
                  (parse-type-expr types ftype #:funs funs
                                   #:type-by-hname type-by-hname
                                   #:fun-by-hname #f)
                  (stx-e off))]
           [_ (errorf "layout-struct field must be (name type offset): ~a"
                      (stx->datum f))])))
     (check-field-duplicates! parsed form)
     (check-explicit-layout! name size align parsed)
     (type (make-label-chain labels) 'struct size align 'raw
           (list 'struct parsed))]
    [else (errorf "bad struct form: ~a" (stx->datum form))]))

(define (auto-layout-struct name fields labels)
  (define-values (out-rev _cur _align)
    (for/fold ([out '()] [cur 0] [align 1]) ([f fields])
      (match-define (list fname ft) f)
      (define a (max 1 (type-align ft)))
      (define off (align-up cur a))
      (values (cons (list fname ft off) out) (+ off (type-size ft)) (max align a))))
  (define t0 (make-struct-type name (reverse out-rev) #f))
  (struct-copy type t0 [labels (make-label-chain labels)]))

(define (check-explicit-layout! name size align fields)
  (define natural-align (apply max 1 (map (lambda (f) (type-align (cadr f))) fields)))
  (when (< align natural-align)
    (errorf "layout-struct ~a: align ~a < natural align ~a" name align natural-align))
  (when (not (exact-positive-integer? size))
    (errorf "layout-struct ~a: size must be a positive integer" name))
  (define end 0)
  (for ([f fields])
    (match-define (list fname ft off) f)
    (define a (max 1 (type-align ft)))
    (unless (zero? (modulo off a))
      (errorf "layout-struct ~a: field ~a offset ~a not aligned to ~a" name fname off a))
    (when (< off end)
      (errorf "layout-struct ~a: field ~a overlaps previous field" name fname))
    (set! end (+ off (type-size ft))))
  (when (> end size)
    (errorf "layout-struct ~a: fields need ~a bytes > declared size ~a" name end size)))

(define (type-parts form)
  (if (stx? form)
      (let ([xs (syntax-list-elements form)])
        (and xs (cons (stx-e (car xs)) (cdr xs))))
      (and (pair? form) form)))

(define (type-name-id? x) (or (identifier? x) (symbol? x)))
(define (type-name-of x) (if (identifier? x) (stx-e x) x))

(define (lookup-type-name types id #:type-by-hname [type-by-hname #f])
  (define name (type-name-of id))
  (cond
    [(and type-by-hname (identifier? id))
     (define b (resolve id 0 'type (lambda (_p _s _n) #f)))
     (cond
       [(eq? b 'ambiguous)
        (errorf "ambiguous type name: ~a" name)]
       [(binding? b)
        (or (hash-ref type-by-hname (binding-hname b) #f)
            (errorf "unresolved type binding: ~a" name))]
       [else
        (or (type-env-lookup types name)
            (errorf "unknown type: ~a" name))])]
    [else
     (or (type-env-lookup types name)
         (errorf "unknown type: ~a" name))]))

(define (parse-type-expr types form
                         #:funs [funs (hash)]
                         #:type-by-hname [type-by-hname #f]
                         #:fun-by-hname [fun-by-hname #f])
  (define p (type-parts form))
  (cond
    [(type-name-id? form)
     (lookup-type-name types form #:type-by-hname type-by-hname)]
    [(and p (eq? (car p) 'struct))
     (match p
       [(list _ name)
        (lookup-type-name types name #:type-by-hname type-by-hname)]
       [_ (errorf "bad struct type: ~a" (stx->datum form))])]
    [(and p (eq? (car p) 'array))
     (match p
       [(list _ elem n)
        (define n* (if (stx? n) (stx-e n) n))
        (unless (exact-nonnegative-integer? n*)
          (errorf "array length must be a literal nonnegative integer: ~a" n*))
        (make-array-type
         (parse-type-expr types elem #:funs funs
                          #:type-by-hname type-by-hname
                          #:fun-by-hname fun-by-hname)
         n*)]
       [_ (errorf "bad array type: ~a" (stx->datum form))])]
    [(and p (eq? (car p) 'ptr))
     (match p
       [(list _ target)
        (ptr-to-type
         (parse-type-expr types target #:funs funs
                          #:type-by-hname type-by-hname
                          #:fun-by-hname fun-by-hname))]
       [_ (errorf "bad ptr type: ~a" (stx->datum form))])]
    [(and p (eq? (car p) 'lambda-ptr))
     (match p
       [(list _ fname)
        (unless (type-name-id? fname)
          (errorf "lambda-ptr target must be a function name: ~a" (stx->datum form)))
        (define name (type-name-of fname))
        (define info*
          (cond
            [(and fun-by-hname (identifier? fname))
             (define b (resolve fname 0 'value (lambda (_p _s _n) #f)))
             (and (binding? b)
                  (hash-ref fun-by-hname (binding-hname b) #f))]
            [else (hash-ref funs name #f)]))
        (unless info*
          (errorf "lambda-ptr target is not a function: ~a" name))
        (lambda-ptr-type (fun-info-label info*))]
       [_ (errorf "bad lambda-ptr type: ~a" (stx->datum form))])]
    [else (errorf "bad type expression: ~a" (stx->datum form))]))
