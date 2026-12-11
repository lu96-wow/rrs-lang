#lang racket/base
(require "../../types/api.rkt")

;; rt language prelude.
;;
;; The common expander is language-neutral: it only knows the module protocol
;; and phase-0 macro definitions.  Surface sugar that expands to rt core forms
;; belongs here, as data selected by the rt consumer's language name.
;;
;; `cond` follows Chez/Racket's clause grammar closely:
;;
;;   (cond)                         ; void
;;   (cond [test expr ...] ...)     ; ordinary clause
;;   (cond [test] ...)              ; return the test value
;;   (cond [test => recv] ...)      ; call recv with the test value
;;   (cond [else expr ...])         ; must be last
;;
;; The temporary introduced for the test-only and `=>` forms is typed with
;; `bool`, because rt has no implicit truthiness and no untyped `let`.  `=>`
;; uses `lambda-ptr-call`: rt has no first-class procedure values other than
;; lambda-ptr, so the receiver must evaluate to a lambda-ptr.

(provide rt-prelude-macros)

(require "../../common/api.rkt"
         "../../frontend/api.rkt")

(define (errorf who msg form)
  (raise-syntax-error who msg form))

(define (loc-of s) (and (stx? s) (stx-srcloc s)))

(define (intro-id sym loc) (stx sym empty-scope-set loc '()))

(define (syntax-list elems loc)
  (for/fold ([out (stx '() empty-scope-set loc '())])
            ([x (in-list (reverse elems))])
    (stx (cons x out) empty-scope-set loc '())))

(define (intro-form head loc args)
  (syntax-list (cons (intro-id head loc) args) loc))

(define (body-begin body loc)
  (cond
    [(null? body) (intro-form 'begin loc '())]
    [(null? (cdr body)) (car body)]
    [else (intro-form 'begin loc body)]))

(define (aux-keyword? s name)
  (and (identifier? s) (eq? (stx-e s) name)))

(define (rt-cond stx)
  (define els (stx->list stx))
  (unless els (errorf 'cond "malformed cond" stx))
  (define loc (loc-of stx))
  (let loop ([clauses (cdr els)])
    (cond
      [(null? clauses) (intro-form 'begin loc '())]
      [else
       (define clause-syn (car clauses))
       (define clause (stx->list clause-syn))
       (unless (and clause (pair? clause))
         (errorf 'cond "malformed cond clause" clause-syn))
       (define test (car clause))
       (define body (cdr clause))
       (define else? (aux-keyword? test 'else))
       (when (and else? (pair? (cdr clauses)))
         (errorf 'cond "`else` must be the last cond clause" clause-syn))
       (cond
         [else?
          (when (null? body)
            (errorf 'cond "missing expressions in `else` clause" clause-syn))
          (when (aux-keyword? (car body) '=>)
            (errorf 'cond "`else` clause cannot use `=>`" clause-syn))
          (body-begin body loc)]
         [(and (pair? body) (aux-keyword? (car body) '=>))
          (unless (and (= 2 (length body)) (not (aux-keyword? (cadr body) 'else)))
            (errorf 'cond "`=>` clause must be (test => receiver)" clause-syn))
          (define t (intro-id 'cond-tmp (loc-of test)))
          (define recv (cadr body))
          (define rest (loop (cdr clauses)))
          ;; let : (((bool t) test)) (if t (lambda-ptr-call recv t) rest)
          (define binding
            (syntax-list
             (list (syntax-list (list (intro-id 'bool loc) t) loc) test)
             loc))
          (intro-form 'let loc
                      (list (syntax-list (list binding) loc)
                            (intro-form 'if loc
                                        (list t
                                              (intro-form 'lambda-ptr-call loc
                                                          (list recv t))
                                              rest))))]
         [(null? body)
          ;; (let (((bool t) test)) (if t t rest))
          (define t (intro-id 'cond-tmp (loc-of test)))
          (define rest (loop (cdr clauses)))
          (define binding
            (syntax-list
             (list (syntax-list (list (intro-id 'bool loc) t) loc) test)
             loc))
          (intro-form 'let loc
                      (list (syntax-list (list binding) loc)
                            (intro-form 'if loc (list t t rest))))]
         [else
          (define rest (loop (cdr clauses)))
          (intro-form 'if loc (list test (body-begin body loc) rest))])])))

(define rt-prelude-macros
  (hash 'cond rt-cond))
