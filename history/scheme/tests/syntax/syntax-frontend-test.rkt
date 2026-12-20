#lang racket/base

;; Scheme surface-syntax frontend + negative conformance tests.
;;
;; Grammar-oriented checks:
;;   1. reader normalization per datum/literal item;
;;   2. macro expansion of prelude/core forms into the frozen core set;
;;   3. full driver compilation of one representative positive program per
;;      syntax group;
;;   4. negative diagnostics for every syntax group.
;;
;; Runtime behavior of the positive groups is exercised separately by
;; `syntax-qemu-test.rkt` (qemu-syntax group).

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/string
         "../../../rt/compiler/common/api.rkt"
         "../../../rt/compiler/common/diagnostic.rkt"
         "../../../rt/compiler/common/error.rkt"
         "../../../rt/compiler/macro/api.rkt"
         "../../compiler/reader.rkt"
         "../../compiler/frontend.rkt"
         "../../compiler/imports.rkt"
         "../../compiler/api.rkt"
         "../../compiler/driver.rkt")

(define (diag-msgs ds) (map diagnostic-msg ds))

(define (expand-body src)
  (define world (make-scope-world))
  (define program
    (expand-program (read-program-string src 'm #:module-path 'm)
                    #:scope-world world))
  (define mm (program-module program 'm))
  (for/list ([f (in-list (macro-module-syntax mm))]
             #:when (not (eq? (syntax-head-symbol f) 'require)))
    (stx->datum f)))

(define (main-expanded expr [prelude ""])
  (define forms
    (expand-body
     (format "(module m scheme ~a (define (main) ~a))" prelude expr)))
  (define main-datum (last forms))
  (caddr (caddr main-datum)))

(define (reader-error-message src)
  (with-handlers ([exn:fail? exn-message])
    (read-program-string src 'm)
    #f))

(define (failure-text e)
  (define ds (exn->diagnostics e))
  (string-join
   (for/list ([d (in-list ds)])
     (format "~a: ~a" (diagnostic-who d) (diagnostic-msg d)))
   "\n"))

(define (analyze-program-source source label)
  (define world (make-scope-world))
  (define program
    (expand-program (read-program-string source label)
                    #:scope-world world))
  (define source-order (macro-program-source-order program))
  (define entry-path (last source-order))
  (analyze-scheme-program program (entry-module entry-path)
                          #:scope-world world))

(define (check-compile-negative label rx source)
  (define text
    (with-handlers
        ([exn:fail? (lambda (e) (failure-text e))])
      (define-values (analysis diags)
        (analyze-program-source source label))
      (if analysis
          #f
          (string-join
           (for/list ([d (in-list diags)])
             (format "~a: ~a" (diagnostic-who d) (diagnostic-msg d)))
           "\n"))))
  (cond
    [(not text)
     (error 'scheme-syntax-negative
            "~a: expected compile failure matching ~a" label rx)]
    [(regexp-match? rx text) (void)]
    [else
     (error 'scheme-syntax-negative
            "~a: expected diagnostic ~a, got:\n~a"
            label rx text)]))

;; ---------------------------------------------------------------------------
;; 1. reader: comments, brackets, literals, shorthand, module paths, errors

(define lex-src
  "(module lex scheme
     ; line comment
     #| outer #| nested |# outer |#
     #;(ignored datum)
     (lists [1 2] {3 . 4} ())
     (quotes 'x `(,y ,@z))
     (chars #\\space #\\newline #\\tab #\\a #\\()
     (bools #t #true #f #false)
     (bytes #u8(0 255) #vu8(1 2))
     (vecs #(1 a) #())
     (syms |a b| ||)
     (str \"a\\n\\t\\r\\a\\b\\v\\f\\0\\\"\\\\\")
     (nums 0 -42 +42 1152921504606846976))")

(check-equal?
 (stx->datum (last (read-program-string lex-src 'lex)))
 '(module lex scheme
    (require #%scheme-default-syntax)
    (lists (1 2) (3 . 4) ())
    (quotes 'x `(,y ,@z))
    (chars (#%utf8 space) (#%utf8 newline) (#%utf8 tab) (#%utf8 a)
           (#%utf8 |(|))
    (bools #t #t #f #f)
    (bytes (#%bytes 0 255) (#%bytes 1 2))
    (vecs (#%vector 1 a) (#%vector))
    (syms |a b| ||)
    (str (#%string 97 10 9 13 7 8 11 12 0 34 92))
    (nums 0 -42 42 1152921504606846976)))

(check-equal?
 (stx->datum (last (read-program-string "scheme (define (main) 42)")))
 '(module (<scheme>) scheme
    (require #%scheme-default-syntax)
    (define (main) 42)))

(check-equal?
 (stx->datum (last (read-program-string
                    "(module (foo bar) scheme (define (main) 42))" 'm)))
 '(module (foo bar) scheme
    (require #%scheme-default-syntax)
    (define (main) 42)))

;; empty list and symbol nil are distinct datums
(check-equal?
 (expand-body
  "(module m scheme
     (define a '())
     (define b 'nil)
     (define c '|nil|)
     (define (main) 0))")
 '((#%define-values (a) (quote ()))
   (#%define-values (b) (quote nil))
   (#%define-values (c) (quote |nil|))
   (#%define-values (main) (lambda () 0))))

(check-regexp-match #rx"mismatched closing bracket"
                    (reader-error-message
                     "(module m scheme (define x [1 2)))"))
(check-regexp-match #rx"unterminated block comment"
                    (reader-error-message "#| open"))
(check-regexp-match #rx"only exact integer literals"
                    (reader-error-message "(module m scheme (define x 1.5))"))
(check-regexp-match #rx"bytevector element"
                    (reader-error-message "(module m scheme (define x #u8(256)))"))
(check-regexp-match #rx"unterminated list"
                    (reader-error-message "(module m scheme (define x 1)"))

;; ---------------------------------------------------------------------------
;; 2. macro expansion contracts (sugar -> frozen core forms)

(check-equal? (main-expanded "(let () 42)")
              '((lambda () 42)))
(check-equal? (main-expanded "(let ((x 1) (y 2)) (+ x y))")
              '((lambda (x y) (+ x y)) 1 2))
(check-equal? (main-expanded "(let* () 42)")
              '((lambda () 42)))
(check-equal? (main-expanded "(let* ((x 1)) x)")
              '((lambda (x) ((lambda () x))) 1))
(check-equal? (main-expanded "(let* ((x 1) (y (+ x 1))) (+ x y))")
              '((lambda (x)
                  ((lambda (y) ((lambda () (+ x y)))) (+ x 1)))
                1))
(check-equal?
 (main-expanded "(cond ((= x 0) 10) ((= x 1) 20) (else 30))")
 '(if (= x 0) (begin 10) (if (= x 1) (begin 20) (begin 30))))
(check-equal? (main-expanded "(when t a b)")
              '(if t (begin a b) #f))
(check-equal? (main-expanded "(unless t a b)")
              '(if t #f (begin a b)))
(check-equal? (main-expanded "(and a b c)")
              '(if a (if b c #f) #f))
(check-equal? (main-expanded "(or a b c)")
              '((lambda (t) (if t t ((lambda (t) (if t t c)) b))) a))
(check-equal?
 (main-expanded "(case x ((1 2) a) (else b))")
 '((lambda (case-key)
     (if (member case-key (quote (1 2))) (begin a) (begin b)))
   x))
(check-equal? (main-expanded "(append)")
              '(quote ()))
(check-equal? (main-expanded "(append x y z)")
              '(%append2 x (%append2 y z)))
(check-equal? (main-expanded "(list 1 2)")
              '(cons 1 (cons 2 (quote ()))))
(check-equal? (main-expanded "(vector 1 2)")
              '(list->vector (cons 1 (cons 2 (quote ())))))
(check-equal? (main-expanded "(vector)")
              '(list->vector (quote ())))

(check-equal?
 (expand-body
  "(module m scheme
     (define-struct p (x y))
     (struct q (a))
     (define (main) 0))")
 '((#%define-struct p (x y))
   (#%define-struct q (a))
   (#%define-values (main) (lambda () 0))))

(check-equal?
 (main-expanded "`(a ,(dbl y))"
                "(define-syntax dbl
                   (syntax-rules () [(_ x) (+ x x)]))")
 '(quasiquote (a (unquote (+ y y)))))

(check-equal?
 (expand-body
  "(module m scheme
     (begin-for-syntax (define n 40))
     (define-syntax get
       (lambda (stx)
         (syntax-case stx ()
           [(_) (datum->syntax stx n)])))
     (define (main) (get)))")
 '((#%define-values (main) (lambda () 40))))

(check-equal?
 (expand-body
  "(module m scheme
     (define-syntax m
       (lambda (stx)
         (syntax-case stx (=>)
           [(_ x => y) (syntax (list x y))]
           [(_ x ...) (with-syntax ((n 9))
                        (syntax (list x ... n)))])))
     (define (a) (m 1 => 2))
     (define (b) (m 1 2 3))
     (define (main) 42))")
 '((#%define-values (a) (lambda () (cons 1 (cons 2 (quote ())))))
   (#%define-values (b)
     (lambda ()
       (cons 1 (cons 2 (cons 3 (cons 9 (quote ())))))))
   (#%define-values (main) (lambda () 42))))

(check-equal?
 (expand-body
  "(module m scheme
     (define-syntax fd
       (lambda (stx)
         (syntax-case stx ()
           [(_ x) (number? (syntax->datum (syntax x))) (syntax (quote number))]
           [(_ x) (syntax (quote other))])))
     (define (main) 0))")
 '((#%define-values (main) (lambda () 0))))

(check-equal?
 (expand-body
  "(module m scheme
     (define x 1)
     (replace (define x (+ 40 2)))
     (define (main) x))")
 '((#%define-values (x) 1)
   (replace (#%define-values (x) (+ 40 2)))
   (#%define-values (main) (lambda () x))))

;; ---------------------------------------------------------------------------
;; 3. representative full-pipeline positive program per syntax group

(define positive-programs
  (list
   (list "reader"
         "(module m scheme
            #| comment |#
            (define (main)
              (let ((v #(40 2)) (b #u8(1 2)) (s \"λ\"))
                (if (and (= (vector-ref v 0) 40)
                         (= (bytes-ref b 1) 2)
                         (string? s))
                    42 0))))")
   (list "core-forms"
         "(module m scheme
            (define counter 40)
            (define (multi x) (+ x 1))
            (define (main)
              (#%app + (#%datum 40) (multi counter))))")
   (list "prelude"
         "(module m scheme
            (define (main)
              (let loop ((i 0) (acc 0))
                (cond ((= i 5) (case acc ((10) acc) (else 0)))
                      (else (loop (+ i 1) (+ acc i)))))))")
   (list "macros"
         "(module m scheme
            (define-syntax dbl (syntax-rules () [(_ x) (+ x x)]))
            (begin-for-syntax (define n 20))
            (define-syntax off
              (lambda (stx) (datum->syntax stx (+ n 2))))
            (define (main) (+ (dbl 10) (off))))")
   (list "quasiquote"
         "(module m scheme
            (define (main)
              (let ((x 41))
                (if (equal? `(a ,(+ x 1) ,@(list 2)) '(a 42 2)) 42 0))))")
   (list "modules-records"
         "(module lib scheme
            (define-struct pos (x y))
            (define base 40)
            (provide (struct-out pos) base))
          (module m scheme
            (require (prefix-in lib: lib))
            (define (main)
              (let ((p (lib:pos lib:base 2)))
                (+ (lib:pos-x p) (lib:pos-y p)))))")
   (list "module-body"
         "(module m scheme
            (begin (define top 40))
            (define (main) (+ top 2)))")))

(for ([entry (in-list positive-programs)])
  (define label (car entry))
  (define source (cadr entry))
  (define-values (analysis diags)
    (analyze-program-source source label))
  (check-true (scheme-program-analysis? analysis)
              (format "~a did not analyze: ~a" label (diag-msgs diags)))
  (check-equal? diags '() (format "~a diagnostics" label))
  (check-equal? (verify-core (scheme-program-analysis-core-module analysis)) '()
                (format "~a core verification failed" label)))

;; One full driver + image composition smoke keeps the fast suite tied to the
;; whole implementation boundary without recompiling the runtime world per
;; grammar group.
(define smoke-source (cadr (assoc "modules-records" positive-programs)))
(define smoke-c (compile-scheme-source smoke-source "smoke"))
(check-true (scheme-compilation? smoke-c))
(check-equal? (verify-core (scheme-compilation-core-module smoke-c)) '())

;; ---------------------------------------------------------------------------
;; 4. negative syntax matrix by grammar group

(define negative-cases
  (list
   ;; core forms / bindings
   (list "core/unbound-variable" #rx"unbound variable: missing"
         "(module m scheme (define (main) missing))")
   (list "core/duplicate-module-def" #rx"duplicate module definition: x"
         "(module m scheme (define x 1) (define x 2) (define (main) x))")
   (list "core/duplicate-formal" #rx"duplicate lambda formal: x"
         "(module m scheme (define (main) (let ((x 1) (x 2)) x)))")
   (list "core/lambda-bad-formals" #rx"lambda formals must be a proper identifier list or rest identifier"
         "(module m scheme (define (main) (lambda (x . 1) x)))")
   (list "core/case-lambda-bad-formals" #rx"case-lambda formals must be a proper identifier list or rest identifier"
         "(module m scheme (define (main) (case-lambda [(x . 1) x])))")
   (list "core/quote-syntax-runtime" #rx"quote-syntax is only valid at expansion time"
         "(module m scheme (define (main) (quote-syntax x)))")
   (list "core/unquote-outside" #rx"unquote is only valid inside quasiquote"
         "(module m scheme (define (main) (unquote 1)))")
   (list "core/unsupported-char" #rx"unsupported char literal: word"
         "(module m scheme (define (main) #\\word))")
   (list "core/empty-begin" #rx"empty begin"
         "(module m scheme (define (main) (begin)))")
   (list "core/set-unbound" #rx"set! target is not a mutable variable: missing"
         "(module m scheme (define (main) (set! missing 1)))")
   (list "core/set-nonid" #rx"set! target must be an identifier"
         "(module m scheme (define (main) (set! (car (list 1)) 2)))")
   (list "core/if-arity" #rx"if expects test then else"
         "(module m scheme (define (main) (if #t 1)))")
   (list "core/app-shape" #rx"#%app expects rator and operands"
         "(module m scheme (define (main) (#%app +)))")
   (list "core/datum-shape" #rx"#%datum expects one datum"
         "(module m scheme (define (main) (#%datum)))")
   (list "core/lambda-arity" #rx"lambda expects formals and body"
         "(module m scheme (define (main) (lambda (x))))")
   (list "core/entry-arity" #rx"entry function must take no parameters"
         "(module m scheme (define (main x) x))")
   (list "core/primitive-arity" #rx"car expects 1 arguments, got 0"
         "(module m scheme (define (main) (car)))")

   ;; prelude / macros / phases
   (list "macro/phase-value-leak" #rx"unbound variable: n"
         "(module m scheme (begin-for-syntax (define n 40)) (define (main) n))")
   (list "macro/let-values-unsupported" #rx"unbound variable: let-values"
         "(module m scheme (define (main) (let-values () 42)))")
   (list "macro/syntax-rules-no-clause" #rx"no matching clause|bad syntax|syntax-rules"
         "(module m scheme (define-syntax one (syntax-rules () [(_ x) x])) (define (main) (one)))")
   (list "macro/define-syntax-bad-shape" #rx"expected \\(define-syntax name rhs\\)"
         "(module m scheme (define-syntax) (define (main) 42))")
   (list "macro/non-transformer-use" #rx"macro transformer is not a procedure"
         "(module m scheme (define-syntax bad 1) (define (main) (bad)))")
   (list "record/duplicate-field" #rx"field names must be distinct"
         "(module m scheme (define-struct bad (x x)) (define (main) 42))")
   (list "record/bad-fields" #rx"define-struct fields must be an identifier list"
         "(module m scheme (define-struct bad (1)) (define (main) 42))")

   ;; modules / protocol
   (list "modules/missing-export" #rx"no such value export: missing"
         "(module lib scheme (define (f) 1) (provide f))
          (module m scheme (require (only-in lib (value missing))) (define (main) 0))")
   (list "modules/import-conflict" #rx"conflicting value imports for f"
         "(module l1 scheme (define (f) 1) (provide f))
          (module l2 scheme (define (f) 2) (provide f))
          (module m scheme (require l1 l2) (define (main) (f)))")
   (list "modules/import-local-conflict" #rx"import conflicts with local definition: x"
         "(module lib scheme (define x 1) (provide x))
          (module m scheme (require lib) (define x 2) (define (main) x))")
   (list "modules/cycle" #rx"module dependency cycle"
         "(module a scheme (require (only-in b (value fb))) (define (fa) (fb)) (provide fa))
          (module b scheme (require (only-in a (value fa))) (define (fb) (fa)) (provide fb))
          (module m scheme (require a) (define (main) 0))")
   (list "modules/provide-undefined" #rx"undefined export: missing"
         "(module m scheme (provide missing) (define (main) 0))")
   (list "modules/provide-conflict" #rx"conflicting exports for x"
         "(module m scheme (define x 1) (define y 2) (provide x (rename-out [y x])) (define (main) 0))")
   (list "modules/replace-not-import" #rx"import conflicts with local definition: x"
         "(module lib scheme (define x 1) (provide x))
          (module m scheme (require lib) (define x 2) (define (main) x))")))

(for ([case (in-list negative-cases)])
  (check-compile-negative (car case) (cadr case) (caddr case)))

(printf "tests/scheme/syntax-frontend: ok\n")
