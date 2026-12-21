#lang racket/base

;; rt frontend v0 subset parser tests.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../common/api.rkt"
         "../../macro/api.rkt"
         "../../lang/rt/reader.rkt"
         "../../lang/rt/frontend.rkt")

(define (parse-source src)
  (define forms (read-program-string src 'test))
  (define prog (expand-program forms))
  (parse-rt-program (map cadr (macro-program-modules prog)) '(app)))

(define (fn named p)
  (for/first ([f (in-list (rt-program-functions p))]
              #:when (eq? (rt-function-name f) named))
    f))

(define p1 (parse-source
            "(module (app) rt
               (define (main) s64 (return 42))
               (provide main))"))
(check-true (rt-program? p1))
(check-equal? (rt-program-entry p1) 'main)
(check-equal? (length (rt-program-functions p1)) 1)
(check-equal? (rt-function-body (fn 'main p1))
              '((return (int 42))))
(check-equal? (rt-function-ret (fn 'main p1)) 's64)

(define p2 (parse-source
            "(module (app) rt
               (define (main) s64
                 (let (((s64 a) 10) ((s64 b) 32))
                   (if (= (add a b) 42) (return 7) (return 8))))
               (define (add (s64 x) (s64 y)) s64 (return (+ x y)))
               (provide main add))"))
(check-equal? (rt-program-entry p2) 'main)
(check-equal? (map rt-function-name (rt-program-functions p2)) '(main add))
(check-equal? (rt-function-params (fn 'add p2)) '((s64 x) (s64 y)))
(check-equal? (rt-function-ret (fn 'add p2)) 's64)
(check-not-false (memq 'call (flatten (rt-function-body (fn 'main p2)))))

;; default rt syntax module macro expands before parse
(define p3 (parse-source
            "(module (app) rt
               (define (main) s64
                 (cond [#t (return 5)] [else (return 6)]))
               (provide main))"))
(check-equal? (rt-function-body (fn 'main p3))
              '((if (bool #t) (return (int 5)) (return (int 6)))))

;; errors
(check-exn exn:fail?
           (lambda ()
             (parse-source
              "(module (app) rt (define (main) s64 (return x)) (provide main))")))
(check-exn exn:fail?
           (lambda ()
             (parse-source
              "(module (app) rt (define (main) u8 (return 1)) (provide main))")))
(check-exn exn:fail?
           (lambda ()
             (parse-source
              "(module (app) rt (define (main) s64 (return (nope 1))) (provide main))")))

(printf "tests/rt/frontend: ok\n")
