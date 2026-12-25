#lang racket/base

;; Scheme module protocol projection tests (Racket-style require/provide specs).

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/vector
         "../../driver.rkt"
         "../../frontend/reader.rkt"
         "../../../compiler/macro/expand-program.rkt"
         "../../../compiler/macro/model.rkt"
         "../../lang/scheme/frontend.rkt")

(define (parse-src src)
  (define forms (read-program-string src '<scheme-module-test>))
  (define mp (expand-program forms))
  (parse-scheme-program (macro-program-modules mp) #f))

(define (compile-src src)
  (compile-scheme-source src '<scheme-module-test>))

;; Compile-and-check helper: projection programs are pure fixnum arithmetic and
;; must produce a non-empty RV64 image through the full pipeline.
(define (check-module-program name src)
  (define prog (parse-src src))
  (check-true (sc-program? prog) name)
  (check-true (> (bytes-length (compile-src src)) 0) name))

;; (scheme base) is accepted as a normal require and built-in core forms work.
(check-module-program
 "scheme base require"
 "(module (app) scheme
    (require (scheme base))
    (define (main) (let ((a 10) (b 32)) (+ a b)))
    (provide main))")

;; only-in / rename-in / duplicate identical imports
(check-module-program
 "only-in and rename-in"
 "(module (m) scheme
    (define x 10)
    (define y 32)
    (define (f z) (+ z x))
    (provide x y f))
  (module (app) scheme
    (require (scheme base)
             (only-in (m) x f)
             (rename-in (m) (y z))
             (only-in (m) f))
    (define (main) (if (= (f z) 42) 42 0))
    (provide main))")

;; prefix-in / except-in / combine-in
(check-module-program
 "prefix/except/combine require"
 "(module (m) scheme
    (define a 10)
    (define b 32)
    (define c 0)
    (provide a b c))
  (module (app) scheme
    (require (scheme base)
             (combine-in (prefix-in m: (except-in (m) c))
                         (only-in (m) c)))
    (define (main) (if (= (+ m:a (+ m:b c)) 42) 42 0))
    (provide main))")

;; provide rename-out / prefix-out
(check-module-program
 "provide rename-out and prefix-out"
 "(module (m) scheme
    (define a 10)
    (define b 32)
    (define c 0)
    (provide (rename-out (a x)) (prefix-out p: b c)))
  (module (app) scheme
    (require (scheme base) (m))
    (define (main) (if (= (+ x (+ p:b p:c)) 42) 42 0))
    (provide main))")

;; all-defined-out / except-out / all-from-out
(check-module-program
 "provide all-defined/except/all-from"
 "(module (base) scheme
    (define a 10)
    (define b 32)
    (define c 0)
    (provide (except-out (all-defined-out) c)))
  (module (re) scheme
    (require (base))
    (provide (all-from-out (base))))
  (module (app) scheme
    (require (scheme base) (re))
    (define (main) (if (= (+ a b) 42) 42 0))
    (provide main))")

;; provide combine-out and prefix-out over all-defined-out
(check-module-program
 "provide combine-out"
 "(module (m) scheme
    (define a 10)
    (define b 32)
    (provide (combine-out (prefix-out p: (all-defined-out))))
    (provide (rename-out (a x))))
  (module (app) scheme
    (require (scheme base) (m))
    (define (main) (if (= (+ x p:b) 42) 42 0))
    (provide main))")

;; missing provided binding is still a diagnostic
(check-exn exn:fail?
           (lambda ()
             (parse-src
              "(module (m) scheme
                 (define x 1)
                 (provide y))")))

(printf "tests/lang/scheme-module: ok\n")
