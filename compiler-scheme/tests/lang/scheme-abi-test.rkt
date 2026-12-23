#lang racket/base

;; Scheme ABI facade + minimal scheme frontend tests (independent from rt).

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/vector
         "../../abi/scheme.rkt"
         "../../frontend/reader.rkt"
         "../../../compiler/macro/expand-program.rkt"
         "../../../compiler/macro/model.rkt"
         "../../lang/scheme/frontend.rkt")

;; tagged value representation helpers
(check-equal? scheme-abi-version 'scheme-abi-v1)
(check-equal? (scheme-make-fixnum 0) 1)
(check-equal? (scheme-make-fixnum 1) 9)
(check-equal? (scheme-make-fixnum -1) -7)
(check-true (scheme-fixnum? (scheme-make-fixnum 42)))
(check-false (scheme-fixnum? abi-immediate-true))
(check-equal? (scheme-fixnum-value (scheme-make-fixnum -12345)) -12345)
(check-exn exn:fail?
           (lambda () (scheme-make-fixnum (expt 2 60))))

(check-equal? (scheme-make-char #x41)
              (bitwise-ior (arithmetic-shift #x41 abi-tag-bits) abi-tag-char))
(check-true (scheme-char? (scheme-make-char #x41)))
(check-equal? (scheme-char-code (scheme-make-char #x1F600)) #x1F600)
(check-exn exn:fail?
           (lambda () (scheme-make-char #xD800)))

(check-equal? (scheme-make-foreign-pointer #x80100000)
              #x80100004)
(check-true (scheme-foreign-pointer? #x80100004))
(check-equal? (scheme-foreign-address #x80100004) #x80100000)
(check-exn exn:fail?
           (lambda () (scheme-make-foreign-pointer #x80100001)))

;; minimal scheme frontend over macro-expanded module syntax
(define (scheme-program-from-source src)
  (define forms (read-program-string src '<scheme-abi-test>))
  (define mp (expand-program forms))
  (parse-scheme-program (macro-program-modules mp) #f))

(define prog
  (scheme-program-from-source
   "(module (app) scheme
      (define (add x y) (if (= x 0) y (add (- x 1) (+ y 1))))
      (define (main) (add 10 32))
      (define (make-adder n) (lambda (x) (+ n x)))
      (define computed (make-adder 5))
      (provide main make-adder computed))"))

(check-true (sc-program? prog))
(define programs-fns (sc-program-functions prog))
(check-true (>= (vector-length programs-fns) 3))
;; literals are tagged at the scheme ABI boundary before any backend sees them
(define (all-exprs e)
  (let loop ([e e] [acc '()])
    (define own (cons e acc))
    (cond
      [(sc-if? e)
       (loop (sc-if-alt e) (loop (sc-if-then e) (loop (sc-if-test e) own)))]
      [(sc-begin? e)
       (for/fold ([acc own]) ([x (in-vector (sc-begin-exprs e))])
         (loop x acc))]
      [(sc-app? e)
       (for/fold ([acc own]) ([x (in-vector (sc-app-args e))])
         (loop x acc))]
      [(sc-prim? e)
       (for/fold ([acc own]) ([x (in-vector (sc-prim-args e))])
         (loop x acc))]
      [else own])))
(define all-consts
  (for*/list ([f (in-vector programs-fns)]
              [x (in-list (all-exprs (sc-function-body f)))]
              #:when (sc-const? x))
    x))
(check-true (ormap (lambda (c) (and (scheme-fixnum? (sc-const-value c))
                                    (= (scheme-fixnum-value (sc-const-value c)) 32)))
                   all-consts))
;; deterministic printable datum
(check-equal? (sc-program->datum prog)
              (sc-program->datum
               (scheme-program-from-source
                "(module (app) scheme
                   (define (add x y) (if (= x 0) y (add (- x 1) (+ y 1))))
                   (define (main) (add 10 32))
                   (define (make-adder n) (lambda (x) (+ n x)))
                   (define computed (make-adder 5))
                   (provide main make-adder computed))")))

(printf "tests/lang/scheme-abi: ok\n")
