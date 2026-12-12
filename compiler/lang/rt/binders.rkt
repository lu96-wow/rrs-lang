#lang racket/base
(require "../../types/api.rkt")

;; rt language consumer: local binder scopes.
;;
;; The common expander intentionally does not know language binders.  This pass
;; walks the expanded syntax stream and adds local scopes for:
;;
;;   define-fun formals, let bindings, block-local define-var, lambda formals
;;
;; It returns a syntax stream with the same forms plus local scopes and
;; value bindings installed in the common scope tables.

(provide annotate-rt-body
         resolve-rt-name)

(require racket/list
         racket/match
         "../../common/api.rkt"
         "../../frontend/api.rkt"
         "declare.rkt"
         "names.rkt")

(define (errorf fmt . args) (apply error 'rt-scope fmt args))

(define (els s) (syntax-list-elements s))

(define (head-name s)
  (define e (els s))
  (and e (identifier? (car e)) (stx-e (car e))))

(define (add-scope-to s sc) (add-syntax-scope s sc))

(define (bind-local! id type [key #f])
  (define k (or key (make-key (stx-e id))))
  (add-binding! (stx-scopes id) 'value (stx-e id)
                (make-binding 'variable (var-binding k type)
                         (value-hname k (stx-e id)))
                0)
  k)

(define (formal-shape? f)
  (match (els f)
    [(list _ v) (identifier? v)]
    [_ #f]))

(define (formal-parts f)
  (match (els f)
    [(list t v) (values t v)]
    [_ (errorf "bad formal: ~a" (stx->datum f))]))

;; Returns (values annotated-body-forms type-env?).  types is the module type
;; environment from the declaration pass.
(define (annotate-rt-body forms types
                         #:funs [funs (hash)]
                         #:type-by-hname [type-by-hname #f]
                         #:fun-by-hname [fun-by-hname #f])
  (define (parse-type t)
    (parse-type-expr types t
                     #:funs funs
                     #:type-by-hname type-by-hname
                     #:fun-by-hname fun-by-hname))
  (define (lookup-fun-info id)
    (cond
      [fun-by-hname
       (define b (resolve id 0 'value (lambda (_p _s _n) #f)))
       (and (binding? b)
            (hash-ref fun-by-hname (binding-hname b) #f))]
      [else (hash-ref funs (stx-e id) #f)]))
  (define (annotate s)
    (define e (els s))
    (define head (head-name s))
    (case head
      [(define-fun) (annotate-define-fun s types)]
      [(define) (annotate-define s types)]
      [(let) (annotate-let s types)]
      [(begin)
       (define e (els s))
       (make-form-syntax 'begin (stx-srcloc s) (stx-scopes s)
                         (annotate-block-forms (cdr e) types))]
      [(when while)
       (define h (car e))
       (define test (cadr e))
       (define body (cddr e))
       (make-form-syntax (stx-e h) (stx-srcloc s) (stx-scopes s)
                         (cons (annotate test)
                               (annotate-block-forms body types)))]
      [(if)
       (make-form-syntax 'if (stx-srcloc s) (stx-scopes s)
                         (map annotate (cdr e)))]
      [(set!)
       (make-form-syntax 'set! (stx-srcloc s) (stx-scopes s)
                         (map annotate (cdr e)))]
      [(return)
       (make-form-syntax 'return (stx-srcloc s) (stx-scopes s)
                         (map annotate (cdr e)))]
      [(lambda) (annotate-lambda s types)]
      [(quote quote-syntax)
       s]
      [else
       ;; Generic recursion.  Type positions and asm instructions are harmless:
       ;; they do not introduce rt value binders here.
       (define e* (els s))
       (if e*
           (make-form-syntax (stx-e (car e*))
                             (stx-srcloc s) (stx-scopes s)
                             (map annotate (cdr e*)))
           s)]))

  (define (annotate-block s types)
    (define e (els s))
    (annotate-block-forms (cdr e) types))

  (define (block-decl-parts f)
    (case (head-name f)
      [(define-var)
       (define fe (els f))
       (els (cadr fe))]
      [(define)
       (define fe (els f))
       (define te (els (cadr fe)))
       (and te (= 2 (length te)) te)]
      [else #f]))

  (define (block-decl? f)
    (define parts (block-decl-parts f))
    (and parts
         (match parts
           [(list t v)
            (and (identifier? v)
                 (with-handlers ([exn:fail? (lambda (_) #f)])
                   (parse-type t) #t))]
           [_ #f])))

  (define (annotate-block-forms body types)
    ;; Surface lambda-ptr declarations are sugar for define-var.
    (define body0 (map normalize-lambda-ptr-form body))
    ;; Collect block-local variable declarations first (letrec binding).
    (define defs (for/list ([f (in-list body0)] #:when (block-decl? f)) f))
    (define sc (new-scope 'local))
    (define body* (for/list ([f (in-list body0)]) (add-scope-to f sc)))
    (for ([f (in-list body*)] #:when (block-decl? f))
      (match (block-decl-parts f)
        [(list t v)
         (define id (add-scope-to v sc))
         (bind-local! id (parse-type t))]
        [_ (errorf "bad local declaration: ~a" (stx->datum f))]))
    (for/list ([f (in-list body*)]) (annotate f)))

  (define (annotate-define-fun s types)
    (define e (els s))
    (match e
      [(list _ name formals ret body ...)
       (define sc (new-scope 'local))
       (define formals* (syntax-list-elements formals))
       (unless formals* (errorf "bad define-fun formals: ~a" (stx->datum s)))
       (define formals** (for/list ([f (in-list formals*)]) (add-scope-to f sc)))
       (define info (lookup-fun-info name))
       (define info-formals (and info (fun-info-formals info)))
       (for ([f (in-list formals**)] [i (in-naturals)])
         (define-values (t v) (formal-parts f))
         (define fi (and info-formals (< i (length info-formals)) (list-ref info-formals i)))
         (bind-local! v
                      (if fi (car fi) (parse-type t))
                      (and fi (cadr fi))))
       (define body* (for/list ([b (in-list body)]) (add-scope-to b sc)))
       (make-form-syntax 'define-fun (stx-srcloc s) (stx-scopes s)
                         (append (list name
                                       (make-syntax-list formals**
                                                         (stx-srcloc formals)
                                                         (stx-scopes formals))
                                       ret)
                                 (annotate-block-forms body* types)))]
      [_ (errorf "bad define-fun: ~a" (stx->datum s))]))

  (define (annotate-lambda s types [info #f])
    (define e (els s))
    (match e
      [(list _ formals ret body ...)
       (define sc (new-scope 'local))
       (define formals* (syntax-list-elements formals))
       (unless formals* (errorf "bad lambda formals: ~a" (stx->datum s)))
       (define formals** (for/list ([f (in-list formals*)]) (add-scope-to f sc)))
       (define info-formals (and info (fun-info-formals info)))
       (for ([f (in-list formals**)] [i (in-naturals)])
         (define-values (t v) (formal-parts f))
         (define fi (and info-formals (< i (length info-formals)) (list-ref info-formals i)))
         (bind-local! v
                      (if fi (car fi) (parse-type t))
                      (and fi (cadr fi))))
       (define body* (for/list ([b (in-list body)]) (add-scope-to b sc)))
       (make-form-syntax 'lambda (stx-srcloc s) (stx-scopes s)
                         (append (list (make-syntax-list formals**
                                                         (stx-srcloc formals)
                                                         (stx-scopes formals))
                                       ret)
                                 (annotate-block-forms body* types)))]
      [_ (errorf "bad lambda: ~a" (stx->datum s))]))

  (define (annotate-let s types)
    (define e (els s))
    (match e
      [(list _ bindings body ...)
       (define bs (syntax-list-elements bindings))
       (unless bs (errorf "bad let bindings: ~a" (stx->datum s)))
       (define sc (new-scope 'local))
       (define bs* (for/list ([b (in-list bs)]) (add-scope-to b sc)))
       ;; letrec: bind all names before annotating inits/body.
       (for ([b (in-list bs*)])
         (match (els b)
           [(list tform init)
            (define bparts (els tform))
            (match bparts
              [(list t v)
               (define id (add-scope-to v sc))
               (bind-local! id (parse-type t))]
              [_ (errorf "bad let binding shape: ~a" (stx->datum b))])]
           [_ (errorf "bad let binding: ~a" (stx->datum b))]))
       (define body* (for/list ([b (in-list body)]) (add-scope-to b sc)))
       (make-form-syntax 'let (stx-srcloc s) (stx-scopes s)
                         (cons (make-syntax-list bs* (stx-srcloc bindings) (stx-scopes bindings))
                               (annotate-block-forms body* types)))]
      [_ (errorf "bad let: ~a" (stx->datum s))]))

  (define (annotate-define s types)
    ;; Surface define: handle function forms and variable forms that the
    ;; declaration pass recognized.  For the first slice, we only add formals
    ;; for the lambda / function shapes; variable init is annotated normally.
    (define e (els s))
    (match e
      [(list _ target rest ...)
       (cond
         [(identifier? target)
          (match rest
            [(list lam)
             (define info (lookup-fun-info target))
             (make-form-syntax 'define (stx-srcloc s) (stx-scopes s)
                               (list target (annotate-lambda lam types info)))]
            [_ s])]
         [else
          (define te (els target))
          (cond
            [(and te (identifier? (car te))
                  (andmap formal-shape? (cdr te))
                  (pair? rest))
             ;; function form: (define (f (τ x) ...) ret body ...)
             (define sc (new-scope 'local))
             (define formals* (for/list ([f (in-list (cdr te))]) (add-scope-to f sc)))
             (define info (lookup-fun-info (car te)))
             (define info-formals (and info (fun-info-formals info)))
             (for ([f (in-list formals*)] [i (in-naturals)])
               (define-values (t v) (formal-parts f))
               (define fi (and info-formals (< i (length info-formals)) (list-ref info-formals i)))
               (bind-local! v
                            (if fi (car fi) (parse-type t))
                            (and fi (cadr fi))))
             (define body* (for/list ([b (in-list (cdr rest))]) (add-scope-to b sc)))
             (make-form-syntax 'define (stx-srcloc s) (stx-scopes s)
                               (append (list (make-syntax-list
                                              (cons (car te) formals*)
                                              (stx-srcloc target)
                                              (stx-scopes target))
                                             (car rest))
                                       (annotate-block-forms body* types)))]
            [(and te (= 2 (length te)) (identifier? (cadr te)))
             (match rest
               [(list init)
                (make-form-syntax 'define (stx-srcloc s) (stx-scopes s)
                                  (list target (annotate init)))]
               [_ s])]
            [else s])])]
      [_ s]))

  (for/list ([f (in-list forms)]) (annotate f)))

;; Helper used by tests/later passes: resolve a value identifier in its scopes.
(define (resolve-rt-name id)
  (resolve id 0 'value (lambda (_phase _space _sym) #f)))
