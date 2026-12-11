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
         parse-type-expr)

(require racket/list
         racket/match
         "../../common/api.rkt"
         "../../frontend/api.rkt")

(struct var-binding (key type) #:transparent)
(struct fun-info (key formals ret) #:transparent) ; formals : (list (type key name))

(struct rt-var-decl (form name binding init-form) #:transparent)
(struct rt-fun-decl (form name info body) #:transparent)

(struct rt-declarations
  (path types structs funs globals decls)
  #:transparent)

(define (errorf fmt . args) (apply error 'rt-declare fmt args))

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

(define (type-datum s) (stx->datum s))

;; ---------------------------------------------------------------------------
;; declaration entry

;; imports : hash name -> (cons 'variable var-binding) | (cons 'procedure fun-info)
(define (declare-rt-module path forms
                           #:imports [imports (hash)]
                           #:type-imports [type-imports (hash)])
  (define types (make-type-env))
  (define funs (make-hash))
  (define globals (make-hash))

  (for ([(name t) (in-hash type-imports)])
    (type-env-add! types name t))
  (for ([(name entry) (in-hash imports)])
    (case (car entry)
      [(variable) (hash-set! globals name (cdr entry))]
      [(procedure) (hash-set! funs name (cdr entry))]
      [else (errorf "bad import entry for ~a" name)]))

  ;; 1) types: collect, then resolve in dependency order.
  (define type-forms
    (for/list ([f (in-list forms)]
               #:when (memq (head-name f) '(struct layout-struct)))
      (type-datum f)))
  (define structs (resolve-type-forms types type-forms path))
  ;; Register type names in the module scope as type bindings.
  (for ([tf (in-list forms)] #:when (memq (head-name tf) '(struct layout-struct)))
    (define e (els tf))
    (define name-id (cadr e))
    (define name (stx-e name-id))
    (define t (type-env-lookup types name))
    (when t
      (add-binding! (stx-scopes name-id) 'type name
                    (binding 'variable t) 0)))

  ;; 2) value declarations in source order.
  (define decls-rev '())
  (define (check-duplicate! name)
    (when (or (hash-has-key? funs name)
              (hash-has-key? globals name)
              (type-env-has? types name))
      (errorf "duplicate module-level name ~a" name)))
  (define (bind-value! name-id key)
    (add-binding! (stx-scopes name-id) 'value (stx-e name-id)
                  (binding 'variable key) 0))
  (define (declare-var! form name-id type-syn init-syn)
    (define name (stx-e name-id))
    (check-duplicate! name)
    (define t (parse-type-expr types (type-datum type-syn)))
    (define b (var-binding (make-key name) t))
    (hash-set! globals name b)
    (bind-value! name-id (var-binding-key b))
    (set! decls-rev (cons (rt-var-decl form name b init-syn) decls-rev)))
  (define (declare-fun! form name-id formals-syn ret-syn body)
    (define name (stx-e name-id))
    (check-duplicate! name)
    (define fmls
      (for/list ([f (in-list formals-syn)])
        (match (formal-els f)
          [(list t v)
           (unless (identifier? v) (errorf "formal name must be an identifier: ~a" (stx->datum v)))
           (list (parse-type-expr types (type-datum t))
                 (make-key (stx-e v))
                 (stx-e v))]
          [_ (errorf "bad formal: ~a" (stx->datum f))])))
    (define info (fun-info (make-key name) fmls (parse-type-expr types (type-datum ret-syn))))
    (hash-set! funs name info)
    (bind-value! name-id (fun-info-key info))
    (set! decls-rev (cons (rt-fun-decl form name info body) decls-rev)))

  ;; Normalize the surface `define` form.  Core define-var / define-fun are
  ;; handled directly.
  (define (declare-define! form)
    (define e (els form))
    (match e
      [(list _ target rest ...)
       (cond
         [(identifier? target)
          ;; (define f (lambda ((τ x) ...) τ body ...))
          (match rest
            [(list lam)
             (define le (els lam))
             (unless (and le (eq? (stx-e (car le)) 'lambda) (>= (length le) 4))
               (errorf "define: expected (define f (lambda ((τ x) ...) τ body ...)): ~a"
                       (stx->datum form)))
             (define formals (syntax-list-elements (cadr le)))
             (unless (and formals (andmap formal-shape? formals))
               (errorf "define: lambda formals must be ((τ x) ...): ~a" (stx->datum form)))
             (declare-fun! form target formals (caddr le) (cdddr le))]
            [_ (errorf "define: variable definitions must use (define (τ name) [init]): ~a"
                       (stx->datum form))])]
         [else
          (define te (els target))
          (cond
            ;; function: (define (f (τ x) ...) τ body ...)
            [(and te (identifier? (car te))
                  (andmap formal-shape? (cdr te))
                  (pair? rest))
             (declare-fun! form (car te) (cdr te) (car rest) (cdr rest))]
            ;; variable: (define (τ name) [init])
            [(and te (= 2 (length te)) (identifier? (cadr te)))
             (define tname (type-datum (car te)))
             (define ok?
               (with-handlers ([exn:fail? (lambda (_) #f)])
                 (parse-type-expr types tname) #t))
             (if ok?
                 (declare-var! form (cadr te) (car te) (and (pair? rest) (car rest)))
                 (errorf "define: ~a is not a declared type name: ~a"
                         tname (stx->datum form)))]
            [else (errorf "bad define: ~a" (stx->datum form))])])]
      [_ (errorf "bad define: ~a" (stx->datum form))]))

  (for ([f (in-list forms)])
    (case (head-name f)
      [(struct layout-struct) (void)]
      [(define-var)
       (define e (els f))
       (unless (and (>= (length e) 2) (pair? (els (cadr e))) (= 2 (length (els (cadr e)))))
         (errorf "bad define-var: ~a" (stx->datum f)))
       (define binding-form (els (cadr e)))
       (declare-var! f (cadr binding-form) (car binding-form)
                     (and (>= (length e) 3) (caddr e)))]
      [(define-fun)
       (define e (els f))
       (unless (and (>= (length e) 4) (identifier? (cadr e)))
         (errorf "bad define-fun: ~a" (stx->datum f)))
       (define formals (syntax-list-elements (caddr e)))
       (unless (and formals (andmap formal-shape? formals))
         (errorf "define-fun: formals must be ((τ x) ...): ~a" (stx->datum f)))
       (declare-fun! f (cadr e) formals (cadddr e) (cddddr e))]
      [(define) (declare-define! f)]
      [else
       (errorf "v1 consumer: unsupported module-level form: ~a" (stx->datum f))]))

  (rt-declarations path types structs funs globals (reverse decls-rev)))

;; ---------------------------------------------------------------------------
;; type declarations and layout (adapted from the historical rt scope pass)

(define (resolve-type-forms types forms path)
  (define names
    (for/list ([f forms])
      (match f [(list _ name _ ...) name] [_ (errorf "bad type form: ~a" f)])))
  (define pending (map cons names forms))
  (define (ready? entry)
    (for/and ([dep (in-list (type-form-deps (cdr entry)))])
      (type-env-has? types dep)))
  (define (loop pending)
    (cond
      [(null? pending) (void)]
      [else
       (define-values (ready rest) (partition ready? pending))
       (when (null? ready)
         (errorf "unresolved or recursive type declarations: ~a"
                 (map car pending)))
       (for ([entry (in-list ready)]) (parse-struct-decl types (cdr entry) path))
       (loop rest)]))
  (loop pending)
  (for/list ([name names])
    (or (type-env-lookup types name)
        (errorf "internal: unresolved type ~a" name))))

(define (type-form-deps form)
  (match form
    [(list 'struct _ fields)
     (append* (for/list ([f fields])
                (match f
                  [(list _ ft) (type-expr-deps ft)]
                  [_ (errorf "struct field must be (name type): ~a" f)])))]
    [(list 'layout-struct _ opts ...)
     (define fields-form
       (findf (lambda (o) (and (list? o) (or (null? o) (list? (car o)))))
              (filter (lambda (o) (not (and (pair? o) (memq (car o) '(size align))))) opts)))
     (unless fields-form (errorf "layout-struct needs a field list: ~a" form))
     (append* (for/list ([f fields-form])
                (match f
                  [(list _ ft _) (type-expr-deps ft)]
                  [_ (errorf "layout-struct field must be (name type offset): ~a" f)])))]
    [_ '()]))

(define (type-expr-deps t)
  (cond
    [(symbol? t) (list t)]
    [(and (pair? t) (eq? (car t) 'struct))
     (match t [(list 'struct name) (list name)] [_ (errorf "bad struct type: ~a" t)])]
    [(and (pair? t) (eq? (car t) 'array))
     (match t [(list 'array elem _) (type-expr-deps elem)] [_ (errorf "bad array type: ~a" t)])]
    [(and (pair? t) (eq? (car t) 'lambda-ptr))
     (match t
       [(list 'lambda-ptr params ret)
        (append (append* (map type-expr-deps params)) (type-expr-deps ret))]
       [_ '()])]
    [else '()]))

(define (parse-struct-decl types form path)
  (match form
    [(list 'struct name fields)
     (unless (symbol? name) (errorf "struct name must be a symbol: ~a" name))
     (when (type-env-has? types name) (errorf "duplicate type ~a" name))
     (define parsed
       (for/list ([f fields])
         (match f
           [(list fname ftype)
            (unless (symbol? fname) (errorf "field name must be a symbol: ~a" fname))
            (list fname (parse-type-expr types ftype))]
           [_ (errorf "struct field must be (name type): ~a" f)])))
     (define t (auto-layout-struct name parsed path))
     (type-env-add! types name t)
     t]
    [(list 'layout-struct name opts ...)
     (unless (symbol? name) (errorf "struct name must be a symbol: ~a" name))
     (when (type-env-has? types name) (errorf "duplicate type ~a" name))
     (define size-opt (findf (lambda (o) (and (pair? o) (eq? (car o) 'size))) opts))
     (define align-opt (findf (lambda (o) (and (pair? o) (eq? (car o) 'align))) opts))
     (define fields-form
       (findf (lambda (o) (and (list? o) (or (null? o) (list? (car o)))))
              (filter (lambda (o) (not (and (pair? o) (memq (car o) '(size align))))) opts)))
     (unless (and size-opt align-opt fields-form)
       (errorf "layout-struct needs (size n) (align n) and a field list: ~a" form))
     (define size (cadr size-opt))
     (define align (cadr align-opt))
     (define parsed
       (for/list ([f fields-form])
         (match f
           [(list fname ftype off)
            (list fname (parse-type-expr types ftype) off)]
           [_ (errorf "layout-struct field must be (name type offset): ~a" f)])))
     (check-explicit-layout! name size align parsed)
     (define labels
       (append (if (symbol? path) (list path) path) (list name)))
     (define t (type (make-label-chain labels) 'struct size align 'raw
                     (list 'struct parsed)))
     (type-env-add! types name t)
     t]
    [_ (errorf "bad struct form: ~a" form)]))

(define (auto-layout-struct name fields path)
  (define-values (out-rev _cur _align)
    (for/fold ([out '()] [cur 0] [align 1]) ([f fields])
      (match-define (list fname ft) f)
      (define a (max 1 (type-align ft)))
      (define off (align-up cur a))
      (values (cons (list fname ft off) out) (+ off (type-size ft)) (max align a))))
  (make-struct-type name (reverse out-rev) path))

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

(define (parse-type-expr types form)
  (cond
    [(symbol? form)
     (or (type-env-lookup types form) (errorf "unknown type: ~a" form))]
    [(and (pair? form) (eq? (car form) 'struct))
     (match form
       [(list 'struct name)
        (or (type-env-lookup types name) (errorf "unknown struct type: ~a" name))]
       [_ (errorf "bad struct type: ~a" form)])]
    [(and (pair? form) (eq? (car form) 'array))
     (match form
       [(list 'array elem n)
        (unless (exact-nonnegative-integer? n)
          (errorf "array length must be a literal nonnegative integer: ~a" n))
        (make-array-type (parse-type-expr types elem) n)]
       [_ (errorf "bad array type: ~a" form)])]
    [(and (pair? form) (eq? (car form) 'lambda-ptr))
     (match form
       [(list 'lambda-ptr params ret)
        (unless (list? params)
          (errorf "lambda-ptr formals must be a list: ~a" params))
        (lambda-ptr-type (for/list ([p (in-list params)]) (parse-type-expr types p))
                         (parse-type-expr types ret))]
       [_ (errorf "bad lambda-ptr type: ~a" form)])]
    [else (errorf "bad type expression: ~a" form)]))
