#lang racket/base
(require "../types/api.rkt")

;; A small, host-backed bootstrap prelude.  The macros are ordinary
;; transformer procedures; the expander has no special knowledge of their
;; names.  Introduced identifiers use an empty scope set, so after the
;; expander flips the macro-introduction scope they resolve in `initial-env`
;; rather than to a use-site binding.
;;
;; The eventual boot-0/boot-1 libraries (01 §7) will replace this file with
;; source written in the language itself.

(provide install-prelude-macros!)
(require racket/list
         "../common/api.rkt"
         "../common/api.rkt"
         "syntax-case.rkt")

(struct prelude-syntax-error exn:fail (who msg srcloc form) #:transparent)
(define (raise-syntax-error who msg form)
  (raise (prelude-syntax-error (format "~a: ~a" who msg)
                               (current-continuation-marks)
                               who msg
                               (and (stx? form) (stx-srcloc form))
                               form)))

;; ---------------------------------------------------------------------------
;; syntax construction helpers

(define (make-syntax-list elems loc scopes)
  (for/fold ([out (stx '() scopes loc (hash))])
            ([x (in-list (reverse elems))])
    (stx (cons x out) scopes loc (hash))))

(define (make-introduced-id sym loc) (stx sym empty-scope-set loc (hash)))
(define (make-introduced-atom d loc) (stx d empty-scope-set loc (hash)))

(define (make-introduced-form head loc args)
  (make-syntax-list (cons (make-introduced-id head loc) args) loc empty-scope-set))

(define (make-introduced-form-with-id head-id loc args)
  (make-syntax-list (cons head-id args) loc empty-scope-set))

(define (datum-form head d loc)
  ;; (#%datum . d)
  (define hid (make-introduced-id head loc))
  (stx (cons hid (make-introduced-atom d loc)) empty-scope-set loc (hash)))

(define (make-id-list ids loc scopes)
  (make-syntax-list ids loc scopes))

(define (use-site-loc s) (stx-srcloc s))
(define (use-site-scopes s) (stx-scopes s))

(define (symbol-named? s name)
  (and (identifier? s) (eq? (stx-e s) name)))

;; ---------------------------------------------------------------------------
;; define / define-syntax

(define (transformer-define stx)
  (define els (stx->list stx))
  (unless (and els (>= (length els) 3))
    (raise-syntax-error 'define "expected (define target expr)" stx))
  (define loc (use-site-loc stx))
  (define target (cadr els))
  (define body (cddr els))
  (cond
    [(identifier? target)
     (define rhs (if (= (length body) 1) (car body) (make-introduced-form 'begin loc body)))
     (make-introduced-form '#%define-values loc
           (list (make-id-list (list target) (stx-srcloc target) (use-site-scopes target))
                 rhs))]
    [(and (stx? target) (pair? (stx-e target)) (identifier? (car (stx-e target))))
     (define name (car (stx-e target)))
     (define formals (cdr (stx-e target)))
     (unless (and (stx? formals) (stx->list formals))
       (raise-syntax-error 'define "malformed function formals" target))
     (define lam (make-introduced-form 'lambda loc (cons formals body)))
     (make-introduced-form '#%define-values loc
           (list (make-id-list (list name) (stx-srcloc name) (use-site-scopes name))
                 lam))]
    [else (raise-syntax-error 'define "bad definition target" stx)]))

(define (transformer-define-syntax stx)
  (define els (stx->list stx))
  (unless (and els (>= (length els) 3))
    (raise-syntax-error 'define-syntax
                         "expected (define-syntax name transformer)" stx))
  (define loc (use-site-loc stx))
  (define target (cadr els))
  (define rhs-forms (cddr els))
  (cond
    [(identifier? target)
     (define rhs (if (= (length rhs-forms) 1)
                     (car rhs-forms)
                     (make-introduced-form 'begin loc rhs-forms)))
     (make-introduced-form '#%define-syntaxes loc
           (list (make-id-list (list target) (stx-srcloc target) (use-site-scopes target))
                 rhs))]
    [(and (stx? target) (pair? (stx-e target)) (identifier? (car (stx-e target))))
     (define name (car (stx-e target)))
     (define args (cdr (stx-e target)))
     (define lam (make-introduced-form 'lambda loc (cons args rhs-forms)))
     (make-introduced-form '#%define-syntaxes loc
           (list (make-id-list (list name) (stx-srcloc name) (use-site-scopes name))
                 lam))]
    [else (raise-syntax-error 'define-syntax "bad definition target" stx)]))

(define (wrap-override form loc)
  (make-introduced-form 'override loc (list form)))

(define (transformer-define/override stx)
  (wrap-override (transformer-define stx) (stx-srcloc stx)))

(define (transformer-define-syntax/override stx)
  (wrap-override (transformer-define-syntax stx) (stx-srcloc stx)))

;; ---------------------------------------------------------------------------
;; let / let*

(define (parse-let-binding b)
  (cond
    [(identifier? b) (list b (datum-form '#%datum #f (use-site-loc b)))]
    [else
     (define els (stx->list b))
     (unless (and els (= (length els) 2) (identifier? (car els)))
       (raise-syntax-error 'let "bad binding" b))
     (list (car els) (cadr els))]))

(define (transformer-let stx)
  (define els (stx->list stx))
  (unless (and els (>= (length els) 3))
    (raise-syntax-error 'let "expected (let ((id init) ...) body ...)" stx))
  (define loc (use-site-loc stx))
  (define bindings (stx->list (cadr els)))
  (unless bindings
    (raise-syntax-error 'let "binding list must be proper" (cadr els)))
  (define parsed (map parse-let-binding bindings))
  (define ids (map car parsed))
  (define inits (map cadr parsed))
  (define body (cddr els))
  (define formal-list (make-syntax-list ids (use-site-loc (cadr els)) (use-site-scopes (cadr els))))
  (define lam (make-introduced-form 'lambda loc (cons formal-list body)))
  (make-introduced-form '#%app loc (cons lam inits)))

(define (transformer-let* stx)
  (define els (stx->list stx))
  (unless (and els (>= (length els) 3))
    (raise-syntax-error 'let* "expected (let* ((id init) ...) body ...)" stx))
  (define loc (use-site-loc stx))
  (define bindings (stx->list (cadr els)))
  (unless bindings
    (raise-syntax-error 'let* "binding list must be proper" (cadr els)))
  (define body (cddr els))
  (define (build bs)
    (cond
      [(null? bs) (if (= (length body) 1) (car body) (make-introduced-form 'begin loc body))]
      [else
       (make-introduced-form 'let loc
             (list (make-syntax-list (list (car bs)) loc (use-site-scopes stx))
                   (build (cdr bs))))]))
  (build bindings))

;; ---------------------------------------------------------------------------
;; conditionals and boolean forms

(define (transformer-cond stx)
  (define els (stx->list stx))
  (unless els (raise-syntax-error 'cond "malformed cond" stx))
  (define loc (use-site-loc stx))
  (define clauses (cdr els))
  (let loop ([cs clauses])
    (cond
      [(null? cs) (datum-form '#%datum #f loc)]
      [else
       (define clause (stx->list (car cs)))
       (unless (and clause (pair? clause))
         (raise-syntax-error 'cond "malformed cond clause" (car cs)))
       (define test (car clause))
       (define body (cdr clause))
       (cond
         [(symbol-named? test 'else)
          (if (= (length body) 1) (car body) (make-introduced-form 'begin loc body))]
         [(null? body)
          (define t (make-introduced-id 'tmp (use-site-loc test)))
          (define lam
            (make-introduced-form 'lambda loc
                  (list (make-id-list (list t) (use-site-loc test) (use-site-scopes test))
                        (make-introduced-form 'if loc (list t t (loop (cdr cs)))))))
          (make-introduced-form '#%app loc (list lam test))]
         [else
          (make-introduced-form 'if loc
                (list test
                      (if (= (length body) 1) (car body) (make-introduced-form 'begin loc body))
                      (loop (cdr cs))))])])))

(define (transformer-when stx)
  (define els (stx->list stx))
  (unless (and els (>= (length els) 3))
    (raise-syntax-error 'when "expected (when test body ...)" stx))
  (define loc (use-site-loc stx))
  (make-introduced-form 'if loc (list (cadr els)
                      (make-introduced-form 'begin loc (cddr els))
                      (datum-form '#%datum #f loc))))

(define (transformer-unless stx)
  (define els (stx->list stx))
  (unless (and els (>= (length els) 3))
    (raise-syntax-error 'unless "expected (unless test body ...)" stx))
  (define loc (use-site-loc stx))
  (make-introduced-form 'if loc (list (cadr els)
                      (datum-form '#%datum #f loc)
                      (make-introduced-form 'begin loc (cddr els)))))

(define (transformer-and stx)
  (define els (stx->list stx))
  (unless els (raise-syntax-error 'and "malformed and" stx))
  (define loc (use-site-loc stx))
  (let loop ([es (cdr els)])
    (cond
      [(null? es) (datum-form '#%datum #t loc)]
      [(null? (cdr es)) (car es)]
      [else (make-introduced-form 'if loc (list (car es) (loop (cdr es))
                                (datum-form '#%datum #f loc)))])))

(define (transformer-or stx)
  (define els (stx->list stx))
  (unless els (raise-syntax-error 'or "malformed or" stx))
  (define loc (use-site-loc stx))
  (let loop ([es (cdr els)])
    (cond
      [(null? es) (datum-form '#%datum #f loc)]
      [(null? (cdr es)) (car es)]
      [else
       (define t (make-introduced-id 'tmp (use-site-loc (car es))))
       (define lam (make-introduced-form 'lambda loc
                         (list (make-id-list (list t) (use-site-loc (car es)) (use-site-scopes (car es)))
                               (make-introduced-form 'if loc (list t t (loop (cdr es)))))))
       (make-introduced-form '#%app loc (list lam (car es)))])))

(define (transformer-not stx)
  (define els (stx->list stx))
  (unless (and els (= (length els) 2))
    (raise-syntax-error 'not "expected (not x)" stx))
  (define loc (use-site-loc stx))
  (make-introduced-form 'if loc (list (cadr els) (datum-form '#%datum #f loc)
                      (datum-form '#%datum #t loc))))

;; ---------------------------------------------------------------------------
;; list / vector constructors

(define (transformer-list stx)
  (define els (stx->list stx))
  (unless els (raise-syntax-error 'list "malformed list" stx))
  (define loc (use-site-loc stx))
  (for/fold ([out (datum-form '#%datum '() loc)]) ([x (in-list (reverse (cdr els)))])
    (make-introduced-form '#%app loc (list (make-introduced-id 'cons loc) x out))))

(define (transformer-vector stx)
  (define els (stx->list stx))
  (unless els (raise-syntax-error 'vector "malformed vector" stx))
  (define loc (use-site-loc stx))
  (define lst (make-introduced-form-with-id (make-introduced-id 'list loc) loc (cdr els)))
  (make-introduced-form '#%app loc (list (make-introduced-id 'list->vector loc) lst)))

;; ---------------------------------------------------------------------------
;; syntax-rules
;;
;; `syntax-rules` is only meaningful at phase 1: it expands to a phase-1
;; expression whose evaluation produces the actual transformer procedure.
;; The rules syntax is captured with `quote-syntax` so it keeps the macro
;; definition context.

(define (transformer-syntax-rules stx)
  (define impl (make-introduced-id 'syntax-rules-impl (stx-srcloc stx)))
  (define rules (datum->syntax #f (list 'quote-syntax stx)))
  (datum->syntax #f (list impl rules)))

;; ---------------------------------------------------------------------------
;; installation

(define prelude-macro-table
  (list (cons 'define transformer-define)
        (cons 'define/override transformer-define/override)
        (cons 'define-syntax transformer-define-syntax)
        (cons 'define-syntax/override transformer-define-syntax/override)
        (cons 'let transformer-let)
        (cons 'let* transformer-let*)
        (cons 'cond transformer-cond)
        (cons 'when transformer-when)
        (cons 'unless transformer-unless)
        (cons 'and transformer-and)
        (cons 'or transformer-or)
        (cons 'not transformer-not)
        (cons 'list transformer-list)
        (cons 'vector transformer-vector)))

;; Phase 0 only gets the module-level macro definition forms.  Language-level
;; sugar (`define`, `let`, `cond`, ...) belongs to each language's own prelude
;; and must not leak into every profile through the common expander.
(define phase0-prelude-names
  '(define-syntax define-syntax/override))

(define (install-prelude-macros! phase0-macro phase1-macro)
  (for ([pr (in-list prelude-macro-table)])
    (define id (car pr))
    (define t (cdr pr))
    (when (memq id phase0-prelude-names)
      (hash-set! phase0-macro id (make-binding 'transformer t)))
    (hash-set! phase1-macro id (make-binding 'transformer t)))
  ;; These are only meaningful where phase-1 code is expanded.
  (hash-set! phase1-macro 'syntax-rules (make-binding 'transformer transformer-syntax-rules))
  (hash-set! phase1-macro 'syntax-case (make-binding 'transformer transformer-syntax-case))
  (hash-set! phase1-macro 'with-syntax (make-binding 'transformer transformer-with-syntax))
  (hash-set! phase1-macro 'syntax (make-binding 'transformer transformer-syntax)))
