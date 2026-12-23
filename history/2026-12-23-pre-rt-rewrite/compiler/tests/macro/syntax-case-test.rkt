#lang racket/base

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../common/api.rkt"
         "../../frontend/reader.rkt"
         "../../macro/api.rkt")

(define (expand-last body)
  (define src (format "(module (app) rt ~a)" body))
  (define forms (read-program-string src #:default-paths '()))
  (define prog (expand-program forms))
  (define mod (macro-program-module prog '(app)))
  (last (map stx->datum (vector->list (macro-module-syntax mod)))))

(define (error-message body)
  (with-handlers ([exn? exn-message])
    (expand-last body)))

;; multiple clauses (no default syntax: input form is kept as data)
(check-equal? (expand-last
               "(define-syntax m (lambda (stx) (syntax-case stx () [(_ x y) (syntax y)] [(_ x) (syntax x)]))) (m 1 2)")
              2)

;; literal matching and wildcard/fender
(check-equal? (expand-last
               "(define-syntax m (lambda (stx) (syntax-case stx (=>) [(_ a => b) (syntax b)] [(_ a b) (syntax a)]))) (m 7 => 9)")
              9)
(check-equal? (expand-last
               "(define-syntax m (lambda (stx) (syntax-case stx () [(_ x) (identifier? (syntax x)) (syntax (quote id))] [(_ x) (syntax (quote other))]))) (m foo)")
              '(quote id))
(check-equal? (expand-last
               "(define-syntax m (lambda (stx) (syntax-case stx () [(_ x) (identifier? (syntax x)) (syntax (quote id))] [(_ x) (syntax (quote other))]))) (m 1)")
              '(quote other))

;; nested ellipsis via syntax template
(check-equal? (expand-last
               "(define-syntax m (lambda (stx) (syntax-case stx () [(_ ((x ...) ...)) (syntax (list (list x ...) ...))]))) (m ((1 2) (3 4)))")
              '(list (list 1 2) (list 3 4)))
(check-equal? (expand-last
               "(define-syntax m (lambda (stx) (syntax-case stx () [(_ ((x ...) ...)) (syntax (list x ... ...))]))) (m ((1 2) (3 4)))")
              '(list 1 2 3 4))

;; with-syntax nested
(check-equal? (expand-last
               "(define-syntax m (lambda (stx) (syntax-case stx () [(_ x y) (with-syntax ([a (syntax x)] [b (syntax y)]) (syntax (list a b)))]))) (m 1 2)")
              '(list 1 2))

;; nested syntax-case shares outer pattern variable
(check-equal? (expand-last
               "(define-syntax m (lambda (stx) (syntax-case stx () [(_ x y) (syntax-case (syntax (wrap y)) () [(_ z) (syntax (list x z))])]))) (m 1 2)")
              '(list 1 2))

;; errors
(check-true (regexp-match? #rx"no matching syntax-case pattern"
                           (error-message
                            "(define-syntax m (lambda (stx) (syntax-case stx () [(_ x) (syntax x)]))) (m)")))
(check-true (regexp-match? #rx"literal must be an identifier"
                           (error-message
                            "(define-syntax m (lambda (stx) (syntax-case stx (1) [(_ x) (syntax x)])))")))

(printf "tests/macro/syntax-case: ok\n")
