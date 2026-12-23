#lang racket/base

;; Small host-backed syntax-phase prelude.
;;
;; These are ordinary transformers.  They are installed only at phase 1, so
;; they do not leak into user modules.

(provide phase-prelude-macros)

(require racket/list
         "../common/api.rkt"
         "context.rkt"
         "../common/error.rkt"
         "syntax-case.rkt"
         "quasiquote.rkt")

(define (id-list ids loc)
  (syntax-list-rebuild ids loc empty-scope-set))

(define (void-form loc)
  (empty-scope-form (make-introduced-id 'void loc) '() loc))

(define (begin-form forms loc)
  (cond
    [(null? forms) (void-form loc)]
    [(null? (cdr forms)) (car forms)]
    [else (empty-scope-form 'begin forms loc)]))

(define (binding->stx b loc)
  (syntax-list-rebuild b loc empty-scope-set))

(define (let-temp-form loc tmp rhs body)
  (empty-scope-form
   (make-introduced-id 'let loc)
   (list (syntax-list-rebuild
          (list (syntax-list-rebuild (list tmp rhs) loc empty-scope-set))
          loc empty-scope-set)
         body)
   loc))

(define (transformer-define stx)
  (define e (syntax-list-elements stx))
  (unless (and e (>= (length e) 3))
    (raise-syntax-error 'define "expected (define target rhs)" stx))
  (define target (cadr e))
  (define body (cddr e))
  (define loc (stx-srcloc stx))
  (cond
    [(identifier? target)
     (define rhs (begin-form body loc))
     (empty-scope-form (make-introduced-id '#%define-values loc)
           (list (id-list (list target) loc) rhs)
           loc)]
    [(and (stx? target) (pair? (stx-e target)) (identifier? (car (stx-e target))))
     (define name (car (stx-e target)))
     (define formals (cdr (stx-e target)))
     (define lam (empty-scope-form (make-introduced-id 'lambda loc)
                       (cons formals body)
                       loc))
     (empty-scope-form (make-introduced-id '#%define-values loc)
           (list (id-list (list name) loc) lam)
           loc)]
    [else (raise-syntax-error 'define "bad definition target" stx)]))

(define (bindings-of stx loc)
  (define bs (syntax-list-elements stx))
  (unless bs
    (raise-syntax-error 'let "expected a binding list" stx))
  (for/list ([b (in-list bs)])
    (define be (syntax-list-elements b))
    (unless (and be (= (length be) 2) (identifier? (car be)))
      (raise-syntax-error 'let "expected (id rhs) bindings" b))
    (list (car be) (cadr be))))

(define (transformer-let stx)
  (define e (syntax-list-elements stx))
  (unless (and e (>= (length e) 3))
    (raise-syntax-error 'let "expected (let ((id rhs) ...) body ...)" stx))
  (define loc (stx-srcloc stx))
  (define bs (bindings-of (cadr e) loc))
  (define ids (map car bs))
  (define inits (map cadr bs))
  (define lam (empty-scope-form (make-introduced-id 'lambda loc) (cons (id-list ids loc) (cddr e)) loc))
  (empty-scope-form lam inits loc))

(define (transformer-let* stx)
  (define e (syntax-list-elements stx))
  (unless (and e (>= (length e) 3))
    (raise-syntax-error 'let* "expected (let* ((id rhs) ...) body ...)" stx))
  (define loc (stx-srcloc stx))
  (define bs (bindings-of (cadr e) loc))
  (define body (cddr e))
  (let loop ([bs bs])
    (cond
      [(null? bs) (begin-form body loc)]
      [else
       (empty-scope-form (make-introduced-id 'let loc)
             (list (syntax-list-rebuild (list (binding->stx (car bs) loc))
                                     loc empty-scope-set)
                   (loop (cdr bs)))
             loc)])))

(define (transformer-cond stx)
  (define e (syntax-list-elements stx))
  (unless e (raise-syntax-error 'cond "malformed cond" stx))
  (define loc (stx-srcloc stx))
  (let loop ([clauses (cdr e)])
    (cond
      [(null? clauses) (void-form loc)]
      [else
       (define c (car clauses))
       (define ce (syntax-list-elements c))
       (unless (and ce (pair? ce))
         (raise-syntax-error 'cond "malformed cond clause" c))
       (define test (car ce))
       (define body (cdr ce))
       (define else? (and (identifier? test) (eq? (stx-e test) 'else)))
       (define arrow?
         (and (pair? body)
              (identifier? (car body))
              (eq? (stx-e (car body)) '=>)))
       (define rest-form (loop (cdr clauses)))
       (cond
         [else?
          (when (pair? (cdr clauses))
            (raise-syntax-error 'cond "else must be last" c))
          (when arrow?
            (raise-syntax-error 'cond "else clause cannot use =>" c))
          (begin-form body loc)]
         [arrow?
          (unless (and (= (length body) 2))
            (raise-syntax-error 'cond "expected (test => receiver)" c))
          (define tmp (fresh-syntax-symbol 'cond-tmp))
          (let-temp-form
           loc tmp test
           (empty-scope-form
            (make-introduced-id 'if loc)
            (list tmp
                  (empty-scope-form (cadr body) (list tmp) loc)
                  rest-form)
            loc))]
         [(null? body)
          (define tmp (fresh-syntax-symbol 'cond-tmp))
          (let-temp-form
           loc tmp test
           (empty-scope-form (make-introduced-id 'if loc)
                             (list tmp tmp rest-form) loc))]
         [else
          (empty-scope-form (make-introduced-id 'if loc)
                (list test (begin-form body loc) rest-form)
                loc)])])))

;; ---------------------------------------------------------------------------
;; Phase-level for / for-list / andmap / ormap macros.

(define (parse-for-clauses stx loc)
  (define e (syntax-list-elements stx))
  (unless (and e (>= (length e) 3))
    (raise-syntax-error 'for "expected (for ([id seq] ...) body ...)" stx))
  (define raw-bindings (syntax-list-elements (cadr e)))
  (unless raw-bindings
    (raise-syntax-error 'for "expected a binding list" (cadr e)))
  (define parsed
    (for/list ([b (in-list raw-bindings)])
      (define be (syntax-list-elements b))
      (unless (and be (= (length be) 2) (identifier? (car be)))
        (raise-syntax-error 'for
                            "expected simple [id sequence] clause"
                            b))
      (list b (car be) (cadr be))))
  (values parsed (cddr e) loc))

(define (map-lambda-form loc ids body seq)
  (define lam
    (empty-scope-form (make-introduced-id 'lambda loc)
                      (cons (id-list ids loc) body)
                      loc))
  (empty-scope-form (make-introduced-id 'map loc)
                    (list lam seq)
                    loc))

(define (for-list-expr clauses body loc)
  (cond
    [(null? clauses)
     (empty-scope-form (make-introduced-id 'list loc)
                       (list (begin-form body loc))
                       loc)]
    [else
     (define first (car clauses))
     (define id (cadr first))
     (define seq (caddr first))
     (define rest (cdr clauses))
     (define lam-body
       (if (null? rest)
           body
           (list (empty-scope-form
                  (make-introduced-id 'for/list loc)
                  (cons (syntax-list-rebuild (map car rest) loc empty-scope-set)
                        body)
                  loc))))
     (define lam
       (empty-scope-form (make-introduced-id 'lambda loc)
                         (cons (id-list (list id) loc) lam-body)
                         loc))
     (define mapped
       (empty-scope-form (make-introduced-id 'map loc)
                         (list lam seq)
                         loc))
     (if (null? rest)
         mapped
         (empty-scope-form (make-introduced-id 'apply loc)
                           (list (make-introduced-id 'append loc) mapped)
                           loc))]))

(define (transformer-for/list stx)
  (define loc (stx-srcloc stx))
  (define-values (clauses body _loc) (parse-for-clauses stx loc))
  (for-list-expr clauses body loc))

(define (transformer-for stx)
  (define loc (stx-srcloc stx))
  (define-values (clauses body _loc) (parse-for-clauses stx loc))
  (cond
    [(null? clauses)
     (begin-form body loc)]
    [else
     (define first (car clauses))
     (define id (cadr first))
     (define seq (caddr first))
     (define inner-body
       (if (null? (cdr clauses))
           body
           (list (empty-scope-form
                  (make-introduced-id 'for loc)
                  (cons (syntax-list-rebuild (map car (cdr clauses))
                                             loc empty-scope-set)
                        body)
                  loc))))
     (empty-scope-form
      (make-introduced-id 'begin loc)
      (list (map-lambda-form loc (list id) inner-body seq)
            (empty-scope-form (make-introduced-id 'void loc) '() loc))
      loc)]))

(define (transformer-andmap stx)
  (define e (syntax-list-elements stx))
  (unless (and e (>= (length e) 3))
    (raise-syntax-error 'andmap "expected (andmap proc list ...)" stx))
  (define loc (stx-srcloc stx))
  (define proc (cadr e))
  (define lists (cddr e))
  (define rs (fresh-syntax-symbol 'andmap-rs))
  (define list-expr
    (empty-scope-form (make-introduced-id 'list loc) lists loc))
  (define map-expr
    (empty-scope-form (make-introduced-id 'apply loc)
                      (list (make-introduced-id 'map loc)
                            proc list-expr)
                      loc))
  (let-temp-form
   loc rs map-expr
   (empty-scope-form
    (make-introduced-id 'if loc)
    (list (empty-scope-form (make-introduced-id 'memq loc)
                            (list (empty-scope-form (make-introduced-id 'quote loc)
                                                    (list (make-stx '#f loc)) loc)
                                  rs)
                            loc)
          (make-stx '#f loc)
          (empty-scope-form
           (make-introduced-id 'if loc)
           (list (empty-scope-form (make-introduced-id 'null? loc) (list rs) loc)
                 (make-stx '#t loc)
                 (empty-scope-form
                  (make-introduced-id 'car loc)
                  (list (empty-scope-form (make-introduced-id 'reverse loc)
                                          (list rs) loc))
                  loc))
           loc))
    loc)))

(define (transformer-ormap stx)
  (define e (syntax-list-elements stx))
  (unless (and e (>= (length e) 3))
    (raise-syntax-error 'ormap "expected (ormap proc list ...)" stx))
  (define loc (stx-srcloc stx))
  (define proc (cadr e))
  (define lists (cddr e))
  (define rs (fresh-syntax-symbol 'ormap-rs))
  (define hit (fresh-syntax-symbol 'ormap-hit))
  (define list-expr
    (empty-scope-form (make-introduced-id 'list loc) lists loc))
  (define map-expr
    (empty-scope-form (make-introduced-id 'apply loc)
                      (list (make-introduced-id 'map loc)
                            proc list-expr)
                      loc))
  (let-temp-form
   loc rs map-expr
   (let-temp-form
    loc hit
    (empty-scope-form
     (make-introduced-id 'filter loc)
     (list (empty-scope-form (make-introduced-id 'lambda loc)
                             (list (id-list (list (make-introduced-id 'v loc)) loc)
                                   (make-introduced-id 'v loc))
                             loc)
           rs)
     loc)
    (empty-scope-form
     (make-introduced-id 'if loc)
     (list (empty-scope-form (make-introduced-id 'null? loc) (list hit) loc)
           (make-stx '#f loc)
           (empty-scope-form (make-introduced-id 'car loc) (list hit) loc))
     loc))))

(define (transformer-when stx)
  (define e (syntax-list-elements stx))
  (unless (and e (>= (length e) 3))
    (raise-syntax-error 'when "expected (when test body ...)" stx))
  (empty-scope-form (make-introduced-id 'if (stx-srcloc stx))
        (list (cadr e) (begin-form (cddr e) (stx-srcloc stx)) (void-form (stx-srcloc stx)))
        (stx-srcloc stx)))

(define (transformer-unless stx)
  (define e (syntax-list-elements stx))
  (unless (and e (>= (length e) 3))
    (raise-syntax-error 'unless "expected (unless test body ...)" stx))
  (empty-scope-form (make-introduced-id 'if (stx-srcloc stx))
        (list (cadr e) (void-form (stx-srcloc stx)) (begin-form (cddr e) (stx-srcloc stx)))
        (stx-srcloc stx)))

(define (transformer-and stx)
  (define e (syntax-list-elements stx))
  (unless e (raise-syntax-error 'and "malformed and" stx))
  (define loc (stx-srcloc stx))
  (let loop ([xs (cdr e)])
    (cond
      [(null? xs) (make-stx #t loc)]
      [(null? (cdr xs)) (car xs)]
      [else (empty-scope-form (make-introduced-id 'if loc) (list (car xs) (loop (cdr xs)) (make-stx #f loc)) loc)])))

(define (transformer-or stx)
  (define e (syntax-list-elements stx))
  (unless e (raise-syntax-error 'or "malformed or" stx))
  (define loc (stx-srcloc stx))
  (let loop ([xs (cdr e)])
    (cond
      [(null? xs) (make-stx #f loc)]
      [(null? (cdr xs)) (car xs)]
      [else
       (define t (fresh-syntax-symbol 'or-tmp))
       (empty-scope-form (make-introduced-id 'let loc)
             (list (syntax-list-rebuild
                    (list (syntax-list-rebuild (list t (car xs)) loc empty-scope-set))
                    loc empty-scope-set)
                   (empty-scope-form (make-introduced-id 'if loc)
                         (list t t (loop (cdr xs)))
                         loc))
             loc)])))

(define (make-stx d loc) (stx d empty-scope-set loc (hash)))

(define (transformer-begin0 stx)
  (define e (syntax-list-elements stx))
  (unless (and e (>= (length e) 2))
    (raise-syntax-error 'begin0 "expected (begin0 first rest ...)" stx))
  (define loc (stx-srcloc stx))
  (define first (cadr e))
  (define rest (cddr e))
  (define tmp (fresh-syntax-symbol 'begin0-tmp))
  (empty-scope-form (make-introduced-id 'let loc)
        (list (syntax-list-rebuild (list (syntax-list-rebuild (list tmp first) loc empty-scope-set))
                                loc empty-scope-set)
              (if (null? rest)
                  tmp
                  (begin-form (append rest (list tmp)) loc)))
        loc))

(define (transformer-case stx)
  (define e (syntax-list-elements stx))
  (unless (and e (>= (length e) 3))
    (raise-syntax-error 'case "expected (case key clause ...)" stx))
  (define loc (stx-srcloc stx))
  (define tmp (fresh-syntax-symbol 'case-key))
  (define (compile clauses)
    (cond
      [(null? clauses) (void-form loc)]
      [else
       (define cl (car clauses))
       (define ce (syntax-list-elements cl))
       (unless (and ce (pair? ce))
         (raise-syntax-error 'case "malformed case clause" cl))
       (define datums (syntax-list-elements (car ce)))
       (define body (cdr ce))
       (cond
         [(and (identifier? (car ce)) (eq? (stx-e (car ce)) 'else))
          (when (pair? (cdr clauses))
            (raise-syntax-error 'case "else must be last" cl))
          (begin-form body loc)]
         [else
          (unless datums
            (raise-syntax-error 'case "datum list must be proper" (car ce)))
          (define datum-list
            (datum->syntax (map stx->datum datums)))
          (define test
            (empty-scope-form (make-introduced-id 'memv loc)
                  (list tmp (empty-scope-form (make-introduced-id 'quote loc) (list datum-list) loc))
                  loc))
          (empty-scope-form (make-introduced-id 'if loc)
                (list test (begin-form body loc) (compile (cdr clauses)))
                loc)])]))
  (empty-scope-form (make-introduced-id 'let loc)
        (list (syntax-list-rebuild (list (syntax-list-rebuild (list tmp (cadr e))
                                                        loc empty-scope-set))
                                loc empty-scope-set)
              (compile (cddr e)))
        loc))

(define (transformer-not stx)
  (define e (syntax-list-elements stx))
  (unless (and e (= (length e) 2))
    (raise-syntax-error 'not "expected (not x)" stx))
  (empty-scope-form (make-introduced-id 'if (stx-srcloc stx))
        (list (cadr e) (make-stx #f (stx-srcloc stx)) (make-stx #t (stx-srcloc stx)))
        (stx-srcloc stx)))

(define phase-prelude-macros
  (hash 'define transformer-define
        'let transformer-let
        'let* transformer-let*
        'cond transformer-cond
        'when transformer-when
        'unless transformer-unless
        'and transformer-and
        'or transformer-or
        'not transformer-not
        'begin0 transformer-begin0
        'case transformer-case
        'syntax-case transformer-syntax-case
        'with-syntax transformer-with-syntax
        'syntax transformer-syntax
        'quasiquote transformer-quasiquote
        'for/list transformer-for/list
        'for transformer-for
        'andmap transformer-andmap
        'ormap transformer-ormap))
