#lang racket/base

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/runtime-path
         "../../common/api.rkt"
         "../../frontend/reader.rkt"
         "../../macro/api.rkt")

(define-runtime-path rt-default-syntax
  "../../../lang-lib/rt-default-syntax.rt")

(define (expand-body body)
  (define src (format "(module (app) rt ~a)" body))
  (define forms (read-program-string src #:default-paths '()))
  (define prog (expand-program forms))
  (define mod (macro-program-module prog '(app)))
  (list src
        (vector->list (macro-module-syntax mod))))

(define (expand-datum body)
  (map stx->datum (cadr (expand-body body))))

(define (expand-last body)
  (last (expand-datum body)))

(define (error-message body)
  (with-handlers ([exn? exn-message])
    (expand-body body)))

;; basics, literals, wildcard
(check-equal? (expand-last
               "(define-syntax m (syntax-rules () [(_ x) (list (quote one) x)] [(_ x y) (list (quote two) x y)])) (m 1)")
              '(list 'one 1))
(check-equal? (expand-last
               "(define-syntax m (syntax-rules () [(_ x) (list (quote one) x)] [(_ x y) (list (quote two) x y)])) (m 1 2)")
              '(list 'two 1 2))
(check-equal? (expand-last
               "(define-syntax m (syntax-rules (=>) [(_ x => y) (list x y)] [(_ x y) (list (quote bad) x y)])) (m 1 => 2)")
              '(list 1 2))

;; improper list and vector
(check-equal? (expand-last
               "(define-syntax m (syntax-rules () [(_ a . b) (quote (a . b))])) (m 1 2 3)")
              '(quote (1 2 3)))
(check-equal? (expand-last
               "(define-syntax m (syntax-rules () [(_ #(x ...)) (list x ...)])) (m #(1 2 3))")
              '(list 1 2 3))

;; nested ellipsis preserves structure
(check-equal? (expand-last
               "(define-syntax m (syntax-rules () [(_ ((x ...) ...)) (list (list x ...) ...)])) (m ((1 2) (3 4)))")
              '(list (list 1 2) (list 3 4)))

;; consecutive ellipsis flattens
(check-equal? (expand-last
               "(define-syntax m (syntax-rules () [(_ ((x ...) ...)) (list x ... ...)])) (m ((1 2) (3 4)))")
              '(list 1 2 3 4))

;; custom ellipsis and escape
(check-equal? (expand-last
               "(define-syntax m (syntax-rules ::: () [(_ x :::) (list x :::)])) (m 1 2 3)")
              '(list 1 2 3))
(check-equal? (expand-last
               "(define-syntax m (syntax-rules () [(_ x) (list x (... ...))])) (m 1)")
              '(list 1 ...))

;; fixed tail split
(check-equal? (expand-last
               "(define-syntax m (syntax-rules () [(_ a x ... z) (list a (list x ...) z)])) (m 1 2 3 4)")
              '(list 1 (list 2 3) 4))
(check-equal? (expand-last
               "(define-syntax m (syntax-rules () [(_ a x ... z) (list a (list x ...) z)])) (m 1 4)")
              '(list 1 (list) 4))

;; errors
(check-true (regexp-match? #rx"duplicate pattern variable"
                           (error-message
                            "(define-syntax m (syntax-rules () [(_ x x) x]))")))
(check-true (regexp-match? #rx"literal must be an identifier"
                           (error-message
                            "(define-syntax m (syntax-rules (1) [(_ x) x]))")))
(check-true (regexp-match? #rx"no matching syntax-rules pattern"
                           (error-message
                            "(define-syntax m (syntax-rules () [(_ x) x])) (m)")))

;; template nodes keep their own srcloc (not the whole syntax-rules span)
(define-values (src forms*)
  (let ([r (expand-body
            "(define-syntax m (syntax-rules () [(_ x) (foo x)])) (m 1)")])
    (values (car r) (cadr r))))
(define forms forms*)
(define (find-id s sym)
  (cond
    [(identifier? s) (and (eq? (stx-e s) sym) s)]
    [(syntax-pair? s) (or (find-id (syntax-car s) sym) (find-id (syntax-cdr s) sym))]
    [(vector? (stx-e s))
     (for/first ([x (in-vector (stx-e s))]) (find-id x sym))]
    [else #f]))
(define foo-id
  (for/first ([f (in-list forms)])
    (find-id f 'foo)))
(check-true (identifier? foo-id))
(define loc (stx-srcloc (find-id foo-id 'foo)))
(define foo-pos (car (car (regexp-match-positions #rx"\\(foo " src))))
(check-true (and loc
                 (>= (srcloc-start loc) foo-pos)
                 (<= (srcloc-start loc) (+ foo-pos 3))))


;; default rt cond test-only clause evaluates test once
(define cond-forms
  (read-program-string
   "(module (app) rt (cond (x)))"
   #:default-paths (list rt-default-syntax)))
(define cond-prog (expand-program cond-forms))
(define cond-out
  (last (map stx->datum
             (vector->list
              (macro-module-syntax
               (macro-program-module cond-prog '(app)))))))
(define (count-sym d sym)
  (cond
    [(eq? d sym) 1]
    [(pair? d) (+ (count-sym (car d) sym) (count-sym (cdr d) sym))]
    [(vector? d)
     (for/sum ([x (in-vector d)]) (count-sym x sym))]
    [else 0]))
(check-equal? (count-sym cond-out 'x) 1)

(printf "tests/macro/syntax-rules: ok\n")
