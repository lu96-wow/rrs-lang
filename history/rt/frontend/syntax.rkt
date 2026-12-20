#lang racket/base

;; Legacy rt syntax host module (kept for explicit host-module tests).
;;
;; The default rt surface macros now live in the real rt module
;; `lang-lib/rt-default-syntax.rt` (module path `#%rt-default-syntax`); the rt
;; reader loads it by file path and injects its declared module path into
;; ordinary modules.  This file remains only for tests that explicitly
;; `(require rt-syntax)` through `#:host-modules`.

(provide rt-syntax-host-module)

(require racket/list
         "../compiler/common/api.rkt"
         "../compiler/macro/api.rkt")

;; ---------------------------------------------------------------------------
;; helpers

(define (errorf who msg form)
  (raise-syntax-error who msg form))

(define (loc-of s) (and (stx? s) (stx-srcloc s)))

(define (intro-id sym loc)
  (make-introduced-id sym loc))

(define (list-stx elems loc)
  (make-syntax-list elems loc empty-scope-set))

(define (intro-form head loc args)
  (make-introduced-form head loc args))

(define (body-begin body loc)
  (cond
    [(null? body) (intro-form 'begin loc '())]
    [(null? (cdr body)) (car body)]
    [else (intro-form 'begin loc body)]))

(define (aux-keyword? s name)
  (and (identifier? s) (eq? (stx-e s) name)))

;; (let (((bool t) test)) (make-body t)), where t is fresh at the test loc.
(define (cond-temp-let loc test make-body)
  (define t (intro-id 'cond-tmp (loc-of test)))
  (define binding
    (list-stx
     (list (list-stx (list (intro-id 'bool loc) t) loc) test)
     loc))
  (intro-form 'let loc
              (list (list-stx (list binding) loc)
                    (make-body t))))

;; ---------------------------------------------------------------------------
;; cond
;;
;;   (cond)                         ; void
;;   (cond [test expr ...] ...)     ; ordinary clause
;;   (cond [test] ...)              ; return the test value
;;   (cond [test => recv] ...)      ; (lambda-ptr-call recv test)
;;   (cond [else expr ...])         ; must be last
;;
;; rt has no implicit truthiness and no untyped let, so the temporary used by
;; the test-only and `=>` clauses is declared `bool`.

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
          (define recv (cadr body))
          (define rest (loop (cdr clauses)))
          ;; (let (((bool t) test)) (if t (lambda-ptr-call recv t) rest))
          (cond-temp-let loc test
                         (lambda (t)
                           (intro-form 'if loc
                                       (list t
                                             (intro-form 'lambda-ptr-call loc
                                                         (list recv t))
                                             rest))))]
         [(null? body)
          ;; (let (((bool t) test)) (if t t rest))
          (define rest (loop (cdr clauses)))
          (cond-temp-let loc test
                         (lambda (t)
                           (intro-form 'if loc (list t t rest))))]
         [else
          (define rest (loop (cdr clauses)))
          (intro-form 'if loc (list test (body-begin body loc) rest))])])))

;; ---------------------------------------------------------------------------
;; Reader-introduced heads
;;
;; `#%utf8`, `#%string`, `#%bytes`, `#%vector` are explicit COMPILER
;; EVALUATION forms, not macros.  The generic expander leaves them opaque; the
;; core evaluator turns them into atoms (char / string / bytevector / vector).
;; Quote is not an rt form: the rt reader rejects quote syntax instead of
;; producing a `#%quote` form.  Do not wrap these forms in a second macro layer
;; here.

(define rt-syntax-transformers
  (hash 'cond rt-cond))

(define rt-syntax-host-module
  (make-host-module 'rt-syntax 'rt rt-syntax-transformers))
