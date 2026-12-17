#lang racket/base

;; Independent rt/scheme backend readers + frontend reader selector.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../common/api.rkt"
         (prefix-in rt-reader: "../../lang/rt/reader.rkt")
         (prefix-in scheme-reader: "../../lang/scheme/reader.rkt")
         (prefix-in selector: "../../frontend/reader.rkt"))

(define (module-datum mp forms)
  (findf (lambda (f)
           (and (pair? (stx->datum f))
                (eq? (car (stx->datum f)) 'module)
                (equal? (cadr (stx->datum f)) mp)))
         forms))

(define (module-body-datums mp forms)
  (define d (stx->datum (module-datum mp forms)))
  (cdddr d))

;; ---------------------------------------------------------------------------
;; backend readers are independent: each reader rejects the other language

(check-exn #rx"rt reader cannot read module language: scheme"
           (lambda ()
             (rt-reader:read-program-string
              "(module app scheme (define x 1) (provide x))"
              'app)))

(check-exn #rx"scheme reader cannot read module language: rt"
           (lambda ()
             (scheme-reader:read-program-string
              "(module app rt (define (main) s64 (return 1)) (provide main))"
              'app)))

;; rt reader always rejects quote; scheme reader always accepts quote.
(check-exn #rx"rt does not support quote/quasiquote syntax"
           (lambda ()
             (rt-reader:read-program-string
              "(module m rt (define x 'a) (provide x))" 'm)))

(define scheme-quoted
  (scheme-reader:read-program-string
   "(module m scheme (define x '(1 . 2)) (provide x))"
   'm #:default-module-paths '()))
(check-equal? (module-body-datums 'm scheme-quoted)
              '((define x (quote (1 . 2))) (provide x)))

;; ---------------------------------------------------------------------------
;; frontend selector reads mixed top-level modules and injects each language's
;; default syntax module only into that language's modules

(define mixed-source
  "(module helper rt
     (define (plus1 (s64 x)) s64 (return (+ x 1)))
     (provide plus1))
   (module app scheme
     (define q '(1 . 2))
     (define (main) 42)
     (provide q main))")

(define mixed-forms
  (selector:read-program-string mixed-source 'mixed))

(check-equal? (map (lambda (f)
                     (define d (stx->datum f))
                     (and (eq? (car d) 'module) (cadr d)))
                   mixed-forms)
              '(#%rt-default-syntax #%scheme-default-syntax helper app))

(define rt-body (module-body-datums 'helper mixed-forms))
(define scheme-body (module-body-datums 'app mixed-forms))
(check-true (and (member '(require #%rt-default-syntax) rt-body) #t))
(check-false (and (member '(require #%scheme-default-syntax) rt-body) #t))
(check-true (and (member '(require #%scheme-default-syntax) scheme-body) #t))
(check-false (and (member '(require #%rt-default-syntax) scheme-body) #t))
(check-true (and (member '(define q (quote (1 . 2))) scheme-body) #t))

;; Selector honors empty default module paths.
(define no-defaults
  (selector:read-program-string mixed-source 'mixed
                                #:default-module-paths '()))
(check-equal? (map (lambda (f) (cadr (stx->datum f))) no-defaults)
              '(helper app))

;; Shorthand input selects the backend reader from the leading tag.
(define scheme-shorthand
  (selector:read-program-string
   "scheme\n(define x 'a)\n(provide x)\n"
   'app #:module-path 'app))
(check-equal? (map (lambda (f) (cadr (stx->datum f))) scheme-shorthand)
              '(#%scheme-default-syntax app))
(check-equal? (module-body-datums 'app scheme-shorthand)
              '((require #%scheme-default-syntax)
                (define x (quote a))
                (provide x)))

(printf "tests/frontend/reader-selector: ok\n")
