#lang racket/base

;; Confirmed module syntax: scheme/rt only, list paths, Racket-style protocol
;; forms, default syntax module injection per language.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../common/api.rkt"
         "../../frontend/reader.rkt"
         (prefix-in rt-reader: "../../lang/rt/reader.rkt")
         (prefix-in scheme-reader: "../../lang/scheme/reader.rkt"))

(define (read-mixed src)
  (read-program-string src 'test))

(define forms
  (read-mixed
   "(module (helper rt) rt
      (define (plus1 (s64 x)) s64 (return (+ x 1)))
      (provide plus1))
    (module (app main) scheme
      (require (only-in (helper rt) plus1))
      (define x '(1 . 2))
      (define (main) 42)
      (provide x main))"))

(define (module-datum forms path)
  (for/first ([f (in-list forms)]
              #:when (let ([d (stx->datum f)])
                       (and (eq? (car d) 'module)
                            (equal? (cadr d) path))))
    (stx->datum f)))

(check-equal? (map (lambda (f) (cadr (stx->datum f))) forms)
              '(#%rt-default-syntax #%scheme-default-syntax (helper rt) (app main)))

(define rt-d (module-datum forms '(helper rt)))
(define scheme-d (module-datum forms '(app main)))
(check-equal? (caddr rt-d) 'rt)
(check-equal? (caddr scheme-d) 'scheme)
(check-true (and (member '(require #%rt-default-syntax) (cdddr rt-d)) #t))
(check-true (and (member '(require #%scheme-default-syntax) (cdddr scheme-d)) #t))
(check-true (and (member '(require (only-in (helper rt) plus1)) (cdddr scheme-d)) #t))
(check-true (and (member '(provide x main) (cdddr scheme-d)) #t))

;; language mismatch is rejected by the independent readers
(check-exn #rx"rt reader cannot read module language: scheme"
           (lambda ()
             (rt-reader:read-program-string
              "(module (app) scheme (define x 1) (provide x))"
              'app #:default-module-paths '())))
(check-exn #rx"scheme reader cannot read module language: rt"
           (lambda ()
             (scheme-reader:read-program-string
              "(module (app) rt (define (main) s64 (return 1)) (provide main))"
              'app #:default-module-paths '())))

(printf "tests/frontend/module-syntax: ok\n")
