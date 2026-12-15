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
  (make-syntax-list ids loc empty-scope-set))

(define (void-form loc)
  (empty-scope-form (make-introduced-id 'void loc) '() loc))

(define (begin-form forms loc)
  (cond
    [(null? forms) (void-form loc)]
    [(null? (cdr forms)) (car forms)]
    [else (empty-scope-form 'begin forms loc)]))

(define (binding->stx b loc)
  (make-syntax-list b loc empty-scope-set))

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
             (list (make-syntax-list (list (binding->stx (car bs) loc))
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
       (cond
         [else?
          (when (pair? (cdr clauses))
            (raise-syntax-error 'cond "else must be last" c))
          (begin-form body loc)]
         [(null? body)
          (empty-scope-form (make-introduced-id 'if loc) (list test test (loop (cdr clauses))) loc)]
         [else
          (empty-scope-form (make-introduced-id 'if loc)
                (list test (begin-form body loc) (loop (cdr clauses)))
                loc)])])))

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
       (define t (fresh-id 'or-tmp loc))
       (empty-scope-form (make-introduced-id 'let loc)
             (list (make-syntax-list
                    (list (make-syntax-list (list t (car xs)) loc empty-scope-set))
                    loc empty-scope-set)
                   (empty-scope-form (make-introduced-id 'if loc)
                         (list t t (loop (cdr xs)))
                         loc))
             loc)])))

(define (make-stx d loc) (stx d empty-scope-set loc (hash)))

(define case-counter 0)
(define (fresh-id base loc)
  (begin0 (datum->syntax #f (string->symbol (format "~a~a" base case-counter)))
          (set! case-counter (add1 case-counter))))

(define (transformer-begin0 stx)
  (define e (syntax-list-elements stx))
  (unless (and e (>= (length e) 2))
    (raise-syntax-error 'begin0 "expected (begin0 first rest ...)" stx))
  (define loc (stx-srcloc stx))
  (define first (cadr e))
  (define rest (cddr e))
  (define tmp (fresh-id 'begin0-tmp loc))
  (empty-scope-form (make-introduced-id 'let loc)
        (list (make-syntax-list (list (make-syntax-list (list tmp first) loc empty-scope-set))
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
  (define tmp (fresh-id 'case-key loc))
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
            (datum->syntax #f (map stx->datum datums)))
          (define test
            (empty-scope-form (make-introduced-id 'memv loc)
                  (list tmp (empty-scope-form (make-introduced-id 'quote loc) (list datum-list) loc))
                  loc))
          (empty-scope-form (make-introduced-id 'if loc)
                (list test (begin-form body loc) (compile (cdr clauses)))
                loc)])]))
  (empty-scope-form (make-introduced-id 'let loc)
        (list (make-syntax-list (list (make-syntax-list (list tmp (cadr e))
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
        'quasiquote transformer-quasiquote))
