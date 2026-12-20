#lang racket/base

;; rt optimizer: constant function folding / inlining.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../compiler/common/api.rkt"
         "../../compiler/macro/api.rkt"
         "../../frontend/api.rkt"
         "../../compiler/backend/api.rkt"
         "../../compiler/driver/driver.rkt")

(define host (hash 'rt-syntax rt-syntax-host-module))

(define (analyze-src src [path 'm])
  (define world (make-scope-world))
  (define forms (read-program-string src))
  (define pe (expand-program forms #:host-modules host #:scope-world world))
  (analyze-rt-module (program-module pe path) #:scope-world world))

(define (diag-msgs diags) (map diagnostic-msg diags))
(define (find-field d key) (cadr (assq key (cdr d))))
(define (core-fun-by-label m l)
  (findf (lambda (f) (equal? (core-fun-label f) l)) (core-module-funs m)))
(define (core-has-call? fun label)
  (define (call-label i)
    (define args (core-instr-args i))
    (case (core-instr-op i)
      [(call)
       (define c (list-ref args 1))
       (and (core-operand-code? c) (core-operand-code-label c))]
      [(tailcall)
       (define c (car args))
       (and (core-operand-code? c) (core-operand-code-label c))]
      [else #f]))
  (for/or ([b (in-list (core-fun-blocks fun))])
    (for/or ([i (in-list (core-block-instrs+term b))])
      (equal? (call-label i) label))))

(define (core-ret-imm fun)
  (define term (core-block-term (car (core-fun-blocks fun))))
  (and (eq? (core-instr-op term) 'ret)
       (let ([v (car (core-instr-args term))])
         (and (core-operand-imm? v) (core-operand-imm-value v)))))

(define src
  "(module m rt
     (define (type-pair) b64 (return 1))
     (define (type-string) b64 (return 2))
     (define (type-string-zero) b64 (return 3))
     (define (type-symbol) b64 (return 4))
     (define (type-vector) b64 (return 5))
     (define (type-bytevector) b64 (return 6))
     (define (sum) b64
       (return (+ (type-pair) (type-string) (type-string-zero)
                  (type-symbol) (type-vector) (type-bytevector))))
     (define (with-param (b64 x)) b64 (return 9))
     (define (id (b64 x)) b64 (return x))
     (define (main) b64
       (return (+ (sum) (with-param (+ 1 2)))))
     (provide main))")

(define-values (a d) (analyze-src src))
(check-equal? (diag-msgs d) '())
(define core (find-field a 'core-module))
(check-equal? (verify-core core) '())
(define main-fun (core-fun-by-label core '(m main)))
(check-false (core-has-call? main-fun '(m sum)))
(check-false (core-has-call? main-fun '(m with-param)))
(check-equal? (core-ret-imm main-fun) 30)

;; Non-constant functions still call, and side-effecting arguments are not
;; discarded by folding a parameterized constant function.
(define side-src
  "(module m rt
     (define (s64 g) 0)
     (define (const (b64 x)) b64 (return 7))
     (define (id (b64 x)) b64 (return x))
     (define (touch) b64 (begin (set! g (+ g 1)) (return 1)))
     (define (main) b64
       (return (+ (id 1) (const (touch)))))
     (provide main))")
(define-values (a2 d2) (analyze-src side-src))
(check-equal? (diag-msgs d2) '())
(define core2 (find-field a2 'core-module))
(check-equal? (verify-core core2) '())
(define main2 (core-fun-by-label core2 '(m main)))
(check-true (core-has-call? main2 '(m id)))
(check-true (core-has-call? main2 '(m const)))
(check-true (core-has-call? main2 '(m touch)))

;; Constant functions are also folded across module imports.
(define cross-src
  "(module app rt
     (require lib)
     (define (main) b64 (return (+ (type-pair) (type-string))))
     (provide main))
   (module lib rt
     (define (type-pair) b64 (return 1))
     (define (type-string) b64 (return 2))
     (provide type-pair type-string))")
(define c (compile-rt-source cross-src 'optimize-cross.rt))
(define cross-core (compilation-core-module c))
(check-equal? (verify-core cross-core) '())
(define cross-main (core-fun-by-label cross-core '(app main)))
(check-false (core-has-call? cross-main '(lib type-pair)))
(check-false (core-has-call? cross-main '(lib type-string)))
(check-equal? (core-ret-imm cross-main) 3)

(printf "tests/rt/optimize: ok\n")
