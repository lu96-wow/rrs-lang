#lang racket/base

;; rt compile-time `define-const` values.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../common/api.rkt"
         "../../macro/api.rkt"
         "../../lang/rt/api.rkt"
         "../../core/api.rkt"
         "../../driver.rkt")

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

;; ---------------------------------------------------------------------------
;; literals, expressions, forward references, bool/char

(define basic-src
  "(module m rt
     (define-const (b64 type-pair) 1)
     (define-const (b64 type-string) (+ type-pair 1))
     (define-const (b64 forward) (+ later 1))
     (define-const (b64 later) 8)
     (define-const (bool yes) #t)
     (define-const (char nl) #\\newline)
     (define-const (s32 neg-five) (- 0 5))
     (define (sum) b64
       (return (+ type-pair type-string forward later)))
     (define (maybe (bool b)) b64
       (return (if (land yes b) type-pair 0)))
     (define (main) b64
       (return (+ (sum) (if (= nl #\\newline) 1 0))))
     (provide type-pair type-string forward later yes nl neg-five sum maybe main))")

(define-values (a d) (analyze-src basic-src))
(check-equal? (diag-msgs d) '())
(define decls (find-field a 'declarations))
(check-equal? (map const-decl-name (rt-declarations-consts decls))
              '(type-pair type-string forward later yes nl neg-five))
(define typed (find-field a 'typed-module))
(check-equal? (map (lambda (c) (ast-literal-datum (rt-const-init c)))
                   (rt-module-consts typed))
              '(1 2 9 8 #t (char 10) -5))
(define core (find-field a 'core-module))
(check-equal? (verify-core core) '())
;; constants generate no runtime globals or functions
(check-equal? (map core-global-label (core-module-globals core)) '())
(check-equal? (map core-fun-label (core-module-funs core))
              '((m sum) (m maybe) (m main)))
(define sum-fun (core-fun-by-label core '(m sum)))
(check-false (core-has-call? sum-fun '(m type-pair)))
(check-equal? (core-ret-imm sum-fun) 20)

;; const used in a global initializer is substituted to a static literal
(define-values (a-g d-g)
  (analyze-src
   "(module m rt
      (define-const (b64 c) 7)
      (define (b64 g) c)
      (define (main) b64 (return g))
      (provide main))"))
(check-equal? (diag-msgs d-g) '())
(define core-g (find-field a-g 'core-module))
(check-equal? (verify-core core-g) '())
(define g-global
  (findf (lambda (g) (equal? (core-global-label g) '(m g)))
          (core-module-globals core-g)))
(check-not-false g-global)
(check-equal? (core-global-init g-global) (core-i 7))

;; ---------------------------------------------------------------------------
;; cross-module value require + rename/re-export

(define cross-src
  #<<EOF
(module app rt
  (require (rename-in mid [base base2] [extra extra]))
  (define (main) b64 (return (+ base2 extra)))
  (provide main))
(module mid rt
  (require (rename-in lib [base base1] [extra extra]))
  (provide (rename-out [base1 base]) extra))
(module lib rt
  (define-const (b64 base) 10)
  (define-const (b64 extra) (+ base 5))
  (define (id (b64 x)) b64 (return x))
  (provide base extra id))
EOF
  )
(define c (compile-rt-source cross-src 'const-cross.rt))
(check-true (compilation? c))
(define cross-core (compilation-core-module c))
(check-equal? (verify-core cross-core) '())
(check-equal? (map core-global-label (core-module-globals cross-core)) '())
(define cross-main (core-fun-by-label cross-core '(app main)))
(check-false (core-has-call? cross-main '(lib id)))
(check-equal? (core-ret-imm cross-main) 25)

;; ---------------------------------------------------------------------------
;; diagnostics

(define (expect-diag src rx)
  (define-values (a d) (analyze-src src))
  (check-false a)
  (check-true (ormap (lambda (m) (regexp-match? rx m)) (diag-msgs d))
              (format "expected ~a in ~a" rx (diag-msgs d))))

(expect-diag
 "(module m rt
    (define-const (b64 x) (+ 1 missing))
    (provide x))"
 #rx"unbound variable")

(expect-diag
 "(module m rt
    (define-const (b64 a) (+ b 1))
    (define-const (b64 b) (+ a 1))
    (provide a b))"
 #rx"cyclic constant")

(expect-diag
 "(module m rt
    (define-const (s64 a) (sizeof s64))
    (define-const (b64 b) (if (= a 8) 1 2))
    (provide a b))"
 #rx"constant initializer is not a compile-time constant")

(expect-diag
 "(module m rt
    (define-const (string s) \"x\")
    (provide s))"
 #rx"constant type must be an immediate scalar")

(expect-diag
 "(module m rt
    (define-const (b64 x) 1)
    (define (set-it) void (set! x 2) (return))
    (provide set-it))"
 #rx"constant cannot be used as a place")

(expect-diag
 "(module m rt
    (define-const (b64 x) 1)
    (define (get-it) (ptr b64) (return (get-addr x)))
    (provide get-it))"
 #rx"constant cannot be used as a place")

(expect-diag
 "(module m rt
    (define-const (b64 x) 1)
    (define (bad) b64 (return (x)))
    (provide bad))"
 #rx"not a function")

(expect-diag
 "(module m rt
    (define-const (b8 x) 300)
    (provide x))"
 #rx"does not fit")

(expect-diag
 "(module m rt
    (define (f) b64 (define-const (b64 x) 1) (return x))
    (provide f))"
 #rx"only allowed at module top level")

(printf "tests/rt/const: ok\n")
