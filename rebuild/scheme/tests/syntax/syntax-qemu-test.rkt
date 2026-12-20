#lang racket/base

;; Scheme syntax conformance (QEMU runtime) checks, grouped by surface grammar.
;;
;; Each group compiles a complete program through the two-world driver and
;; checks the resulting value in QEMU.  The reader/core/prelude/macro/quasiquote
;; conditions are explicit syntax-item matrices; module/protocol and boundary
;; groups use representative multi-module programs.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../../rt/compiler/common/api.rkt"
         "../../../rt/compiler/core/api.rkt"
         "../../compiler/api.rkt"
         "../../compiler/driver.rkt"
         "../../../tests/support/qemu.rkt")

(define (run-program tag source expected)
  (define c (compile-scheme-source source tag
                                   #:expected (and expected
                                                   (scheme-tag-fixnum expected))))
  (define-values (out err)
    (run-qemu-image (scheme-compilation-image c) #:tag tag))
  (values out err))

(define (check-program tag source value)
  (define-values (out err) (run-program tag source value))
  (unless (regexp-match? #rx"AOK" out)
    (error 'scheme-syntax-qemu "~a failed: out=~s err=~s" tag out err)))

(define (all-conditions->if conditions)
  (foldr (lambda (c acc) (format "(if ~a ~a 0)" c acc))
         "42"
         conditions))

(define (check-conditions tag conditions [defs ""])
  (check-program
   tag
   (format "(module m scheme ~a (define (main) ~a))"
           defs
           (all-conditions->if conditions))
   42))

;; ---------------------------------------------------------------------------
;; 1. reader / literals

(check-conditions
 "reader"
 '("(equal? '(1 2 3) (list 1 2 3))"
   "(if (equal? '(1 . 2) (cons 1 2)) (equal? (cdr '(3 . 4)) 4) #f)"
   "(if (null? '()) (if (null? 'nil) #f (symbol? 'nil)) #f)"
   "(if (eq? (car '[10 20]) 10) (equal? '{3 4} (list 3 4)) #f)"
   "(eq? #\\space (string-ref \" \" 0))"
   "(eq? #\\newline (string-ref \"\\n\" 0))"
   "(eq? #\\tab (string-ref \"\\t\" 0))"
   "(eq? #\\a (string-ref \"a\" 0))"
   "(eq? #\\( (string-ref \"(\" 0))"
   "(let ((s \"a\\n\\t\\r\\a\\b\\v\\f\\0\\\"\\\\\"))
      (if (= (string-length s) 11)
          (if (eq? (string-ref s 0) #\\a)
              (if (eq? (string-ref s 1) #\\newline)
                  (if (eq? (string-ref s 2) #\\tab)
                      (if (eq? (string-ref s 9) #\\\")
                          (eq? (string-ref s 10) #\\\\)
                          #f)
                      #f)
                  #f)
              #f)
          #f))"
   "(if (= (string-length \"λx\") 2)
        (if (eq? (string-ref \"λx\" 0) #\\λ)
            (eq? (string-ref \"λx\" 1) #\\x)
            #f)
        #f)"
   "(let ((b #u8(0 10 255)) (c #vu8(1 2)))
      (if (bytes? b)
          (if (= (bytes-length b) 3)
              (if (= (bytes-ref b 0) 0)
                  (if (= (bytes-ref b 2) 255)
                      (if (= (bytes-length c) 2)
                          (= (bytes-ref c 1) 2)
                          #f)
                      #f)
                  #f)
              #f)
          #f))"
   "(let ((v #(40 2)) (e #()))
      (if (vector? v)
          (if (= (vector-length v) 2)
              (if (= (vector-ref v 0) 40)
                  (if (= (vector-ref v 1) 2)
                      (= (vector-length e) 0)
                      #f)
                  #f)
              #f)
          #f))"
   "(if (eq? '|a b| (string->symbol \"a b\"))
        (if (eq? '|| (string->symbol \"\"))
            (string=? (symbol->string '|a b|) \"a b\")
            #f)
        #f)"
   "(if #true (if #false #f (eq? #t #true)) #f)"
   "(if (= +42 42)
        (if (= -42 (- 0 42))
            (= 1152921504606846976 (+ 1152921504606846975 1))
            #f)
        #f)"))

;; ---------------------------------------------------------------------------
;; 2. core forms and binding

(check-conditions
 "core-forms"
 '("(= ((lambda (x) (+ x 1)) 41) 42)"
   "(= ((lambda () 42)) 42)"
   "(= ((lambda args (length args)) 1 2 3) 3)"
   "(= ((lambda (a . rest) (+ a (length rest))) 40 1 2) 42)"
   "(= ((lambda all (car all)) 42 0) 42)"
   "(= (multi 41) 42)"
   "(eq? (#%app + 40 2) 42)"
   "(eq? (#%datum 42) 42)"
   "(equal? (quote (1 2)) (list 1 2))"
   "(if 0 (if '() (if \"\" #t #f) #f) #f)"
   "(if #f #f #t)"
   "(= (begin 1 2 42) 42)"
   "(let ((x 1))
      (begin (set! x 40) (set! x (+ x 2)) (= x 42)))"
   "(let ((old counter))
      (begin
        (set! counter (+ counter 2))
        (if (= counter 42)
            (begin (set! counter old) #t)
            #f)))"
   "(eq? 'foo (string->symbol \"foo\"))"
   "(let ((if (lambda (a b c) (+ a b c))))
      (= (if 10 20 12) 42))"
   "(let ((+ (lambda (x y) 42)))
      (= (+ 1 2) 42))")
 "(define counter 40)
  (define (multi x) (box x) (+ x 1))")

;; ---------------------------------------------------------------------------
;; 3. prelude surface macros

(check-conditions
 "prelude"
 '("(eq? (let () 42) 42)"
   "(eq? (let* () 42) 42)"
   "(= (let loop ((i 0) (acc 0))
         (if (= i 10) acc (loop (+ i 1) (+ acc i))))
       45)"
   "(= (letrec ((fact (lambda (n) (if (zero? n) 1 (* n (fact (- n 1)))))))
         (fact 5))
       120)"
   "(letrec ((even? (lambda (n) (if (zero? n) #t (odd? (- n 1)))))
             (odd? (lambda (n) (if (zero? n) #f (even? (- n 1))))))
      (if (even? 10) (odd? 9) #f))"
   "(letrec* ((a 20) (b (+ a 22))) (= a 20))"
   "(letrec () 42)"
   "(= (letrec ((x 1) (y (+ x 1))) (+ x y)) 3)"
   "(= (let ((n 40)) (begin0 (+ n 2) (set! n 100))) 42)"
   "(let ((n (box 0)))
      (let ((v (begin0 42 (set-box! n 1) (set-box! n 41))))
        (if (= v 42) (= (unbox n) 41) #f)))"
   "(= (cond ((+ 40 2) => (lambda (x) x))) 42)"
   "(= (cond (#f 0) ((+ 40 2) => (lambda (x) x)) (else 0)) 42)"
   "(= (cond (#f 0) ((+ 40 2))) 42)"
   "(eq? (cond (#f 0)) #f)"
   "(eq? (cond) #f)"
   "(boolean? #t)"
   "(boolean? #f)"
   "(not (boolean? 0))"
   "(char? #\\a)"
   "(not (char? \"a\"))"
   "(void? (void))"
   "(void? (void 1 2))"
   "(not (void? 1))"
   "(= (let ((x 1)) (let ((x 2) (y x)) (+ x y))) 3)"
   "(= (let* ((x 1) (y (+ x 1)) (z (+ y 1))) (+ x y z)) 6)"
   "(= (let ((x 1)) (let* ((x (+ x 1)) (y x)) (+ x y))) 4)"
   "(let ((n (box 0)))
      (let ((v (cond
                 ((= (unbox n) 1) 0)
                 ((begin (set-box! n 1) #t) 40)
                 (else 0))))
        (if (= v 40) (= (unbox n) 1) #f)))"
   "(= (cond (#f 0) (else 42)) 42)"
   "(let ((n (box 0)))
      (begin
        (when #t
          (set-box! n 1)
          (set-box! n (+ (unbox n) 41)))
        (= (unbox n) 42)))"
   "(let ((n (box 0)))
      (begin (when #f (set-box! n 1)) (= (unbox n) 0)))"
   "(let ((n (box 0)))
      (begin
        (unless #t (set-box! n 1))
        (unless #f (set-box! n 42))
        (= (unbox n) 42)))"
   "(= (and 1 2 3) 3)"
   "(eq? (and) #t)"
   "(let ((n (box 0)))
      (begin (and #f (set-box! n 1)) (= (unbox n) 0)))"
   "(let ((n (box 0)))
      (begin
        (and #t (begin (set-box! n 1) #t) #t)
        (= (unbox n) 1)))"
   "(= (or #f 0 42) 0)"
   "(eq? (or) #f)"
   "(let ((n (box 0)))
      (let ((v (or
                 (begin (set-box! n (+ (unbox n) 1)) #f)
                 (begin (set-box! n (+ (unbox n) 1)) 40)
                 (begin (set-box! n 100) 99))))
        (if (= v 40) (= (unbox n) 2) #f)))"
   "(let ((n (box 0)))
      (let ((v (case (begin (set-box! n (+ (unbox n) 1)) 'b)
                  [(a) 0]
                  [(b) 40]
                  [else 0])))
        (if (= v 40) (= (unbox n) 1) #f)))"
   "(= (case '(1 2) [((1 2)) 42] [else 0]) 42)"
   "(= (case #\\a [(#\\b) 0] [(#\\a) 42] [else 0]) 42)"
   "(= (case \"abc\" [(\"def\") 0] [(\"abc\") 42] [else 0]) 42)"
   "(eq? (case 'z [(a) 1]) #f)"
   "(let ((f (case-lambda [() 0] [(x) (+ x 1)] [(x y) (+ x y)])))
      (if (= (f) 0)
          (if (= (f 41) 42)
              (= (f 20 22) 42)
              #f)
          #f))"
   "(null? (list))"
   "(= (length (list 1 2 3)) 3)"
   "(= (vector-length (vector)) 0)"
   "(let ((v (vector 40 2)))
      (if (= (vector-ref v 0) 40) (= (vector-ref v 1) 2) #f))"
   "(equal? (list (vector 1 2) (list 3 4))
            (list (vector 1 2) (list 3 4)))"))

;; ---------------------------------------------------------------------------
;; 4. macros: syntax-rules / hygiene / syntax-case / phase values

(define macro-defs
  "(define-syntax swap-args
     (syntax-rules ()
       [(_ f a b) (f b a)]))
   (define-syntax swap!
     (syntax-rules ()
       [(_ a b) (let ((tmp a)) (set! a b) (set! b tmp))]))
   (define-syntax sum-all
     (syntax-rules ()
       [(_ x ...) (+ x ...)]))
   (define-syntax lit
     (syntax-rules (else)
       [(_ else) 1]
       [(_ x) 2]))
   (define-syntax my-and
     (syntax-rules ()
       [(_) #t]
       [(_ e) e]
       [(_ e rest ...) (if e (my-and rest ...) #f)]))
   (define-syntax inc!
     (syntax-rules ()
       [(_ x) (set! x (+ x 1))]))
   (define-syntax nest
     (syntax-rules ()
       [(_ (x ...) ...) (list (list x ...) ...)]))
   (define-syntax custom
     (syntax-rules ::: ()
       [(_ x :::) (+ x :::)]))
   (begin-for-syntax
     (define phase-n 41)
     (define (wrap stx v) (datum->syntax stx (+ v 1))))
   (begin-for-syntax
     (define phase-base 2)
     (define (phase-double x) (+ x x)))
   (define-syntax get-phase
     (lambda (stx)
       (syntax-case stx ()
         [(_) (datum->syntax stx phase-n)])))
   (define-syntax phase-inc
     (lambda (stx)
       (syntax-case stx ()
         [(_) (wrap stx phase-n)])))
   (define-syntax phase-mix
     (lambda (stx)
       (syntax-case stx ()
         [(_) (datum->syntax stx (+ (phase-double 20) phase-base))])))
   (define-syntax sc
     (lambda (stx)
       (syntax-case stx (=>)
         [(_ x => y) (syntax (list x y))]
         [(_ x ...)
          (with-syntax ((n 9))
            (syntax (list x ... n)))])))
   (define-syntax fd
     (lambda (stx)
       (syntax-case stx ()
         [(_ x) (number? (syntax->datum (syntax x)))
          (syntax (quote number))]
         [(_ x) (syntax (quote other))])))")

(define macro-conditions
  '("(= (swap-args - 2 44) 42)"
    "(let ((tmp 1) (x 2))
       (begin
         (swap! tmp x)
         (if (= tmp 2) (= x 1) #f)))"
    "(= (let ((t 5)) (or #f t)) 5)"
    "(= (sum-all) 0)"
    "(= (sum-all 1 2 3) 6)"
    "(= (lit else) 1)"
    "(= (lit nope) 2)"
    "(= (my-and 1 2 42) 42)"
    "(let ((n (box 0)))
       (begin (my-and #f (set-box! n 1)) (= (unbox n) 0)))"
    "(let ((x 41)) (begin (inc! x) (= x 42)))"
    "(equal? (nest (1 2) (3 4)) '((1 2) (3 4)))"
    "(= (custom 10 20 12) 42)"
    "(= (get-phase) 41)"
    "(= (phase-inc) 42)"
    "(= (phase-mix) 42)"
    "(equal? (sc 1 => 2) '(1 2))"
    "(equal? (sc 1 2 3) '(1 2 3 9))"
    "(eq? (fd 3) 'number)"
    "(eq? (fd x) 'other)"))

(check-program
 "macros"
 (format "(module m scheme
            ~a
            (define (main) ~a))"
         macro-defs
         (all-conditions->if macro-conditions))
 42)

;; ---------------------------------------------------------------------------
;; 5. records / module protocol / module-body expressions

(define module-src
  "(module lib scheme
     (define-struct pos (x y))
     (struct empty ())
     (define base 40)
     (define (inc x) (+ x 1))
     (define-syntax twice
       (syntax-rules () [(_ e) (+ e e)]))
     (provide (struct-out pos) (struct-out empty) base inc twice))
   (module app scheme
     (require lib (prefix-in lib: (only-in lib inc)))
     (begin
       (define h 2)
       (replace (define g 40)))
     (define (main)
       (let ((v (pos (twice 20) (empty))))
         (if (pos? v)
             (if (empty? (pos-y v))
                 (if (= (pos-x v) 40)
                     (if (= base 40)
                         (if (= g 40)
                             (if (= h 2)
                                 (if (= (+ (lib:inc 1) (pos-x v)) 42) 42 0)
                                 #f)
                             #f)
                         #f)
                     #f)
                 #f)
             #f))))")

(check-program "records-modules" module-src 42)

;; selectors and re-export chains: rename-in/out, prefix-in/out,
;; only-in, except-in/out, all-from-out, all-defined-out, replace provide
(define selector-module-src
  "(module base scheme
     (define-struct pos (x y))
     (define base 40)
     (define (inc x) (+ x 1))
     (define (skip x) (- x 1))
     (define-syntax twice
       (syntax-rules () [(_ e) (+ e e)]))
     (provide (all-defined-out)))
   (module mid scheme
     (require base)
     (provide (except-out (all-from-out base) skip inc)
              (rename-out [inc plus1])
              (prefix-out p: (all-from-out base))))
   (module app scheme
     (require mid
              (prefix-in pre: mid)
              (rename-in base [inc rinc] [base origin]))
     (define (main)
       (let ((p (pos origin 2)))
         (if (pos? p)
             (if (= (pos-x p) 40)
                 (if (= (pos-y p) 2)
                     (if (= (plus1 41) 42)
                         (if (= (rinc 41) 42)
                             (if (= (twice 21) 42)
                                 (if (= p:base 40)
                                     (if (= (pre:pos-x p) 40) 42 0)
                                     0)
                                 0)
                             0)
                         0)
                     0)
                 0)
             0))))")

(check-program "module-selectors" selector-module-src 42)

;; Module-body expressions evaluate in source order during module init.
(define module-body-src
  "(module m scheme
     (define (mark n) (begin (set-box! order n) n))
     (define order (box 0))
     (begin (set-box! order 1) (set-box! order (+ (unbox order) 1)))
     (define (main)
       (begin
         (set-box! order (+ (unbox order) 40))
         (if (= (unbox order) 42) 42 0))))")

(check-program "module-body-order" module-body-src 42)

;; ---------------------------------------------------------------------------
;; 6. quasiquote / append / list / vector

(define quasi-conditions
  '("(let ((x 40)) (equal? `(a ,x) (list 'a 40)))"
    "(let ((x 40) (ys (list 1 2)))
       (equal? `(a ,x ,@ys) '(a 40 1 2)))"
    "(let ((ys '()))
       (equal? `(a ,@ys b) '(a b)))"
    "(let ((x 40) (ys (list 2 3)))
       (let ((v `#(1 ,x ,@ys)))
         (if (vector? v)
             (if (= (vector-length v) 4)
                 (if (= (vector-ref v 1) 40)
                     (= (vector-ref v 3) 3)
                     #f)
                 #f)
             #f)))"
    "(let ((x 40)) (equal? `(a . ,x) (cons 'a 40)))"
    "(let ((x 1))
       (equal? `(a `(b ,x))
               '(a (quasiquote (b (unquote x))))))"
    "(equal? (let ((y 21)) `(,(dbl y))) (list 42))"
    "(let ((xs (list 1 2)))
       (eq? (append '() xs) xs))"
    "(let ((xs (list 1 2)))
       (eq? (append xs) xs))"
    "(let ((xs (list 1 2)))
       (let ((ys (append xs (list 3))))
         (if (= (length xs) 2)
             (if (= (length ys) 3)
                 (= (list-ref ys 2) 3)
                 #f)
             #f)))"
    "(equal? (append (list 1) (list 2) (list 3 4)) '(1 2 3 4))"
    "(equal? (append '(1) '() '(2)) '(1 2))"))

(check-program
 "quasiquote-append"
 (format "(module m scheme
            (define-syntax dbl
              (syntax-rules () [(_ x) (+ x x)]))
            (define (main) ~a))"
         (all-conditions->if quasi-conditions))
 42)

;; ---------------------------------------------------------------------------
;; 7. fixed single-stack overflow is still a fatal diagnostic

(define overflow-src
  "(module m scheme
     (define (sum n)
       (if (zero? n) 0 (+ n (sum (- n 1)))))
     (define (main) (sum 5000)))")
(define overflow-c (compile-scheme-source overflow-src "stack-overflow"
                                          #:expected #f))
(define-values (overflow-out overflow-err)
  (run-qemu-image (scheme-compilation-image overflow-c)
                  #:tag "stack-overflow"
                  #:stop-pattern #rx"STACK OVERFLOW|TRAP|OK"))
(check-regexp-match #rx"STACK OVERFLOW" overflow-out)

(printf "tests/scheme/syntax-qemu: ok\n")
