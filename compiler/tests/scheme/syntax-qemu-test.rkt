#lang racket/base

;; End-to-end Scheme syntax coverage under QEMU:
;;   - reader literals/comments/brackets/escapes/unicode/nil distinction;
;;   - all 13 language core forms and macro shadowing;
;;   - default prelude macros (let/let*/cond/when/unless/and/or/case/list/
;;     vector/append), quasiquote/unquote/unquote-splicing;
;;   - syntax-rules hygiene/literals/ellipsis/custom ellipsis/nested ellipsis,
;;     recursion, syntax-case/with-syntax/fenders, begin-for-syntax phase values;
;;   - define-struct/struct (including zero fields), module begin/replace,
;;     cross-module syntax/value/struct-out/prefix require;
;;   - compiler-managed scheme -> rt boundary calls (raw/fixnum/boolean/void).

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/list
         racket/path
         racket/runtime-path
         racket/string
         "../../common/api.rkt"
         "../../core/api.rkt"
         "../../lang/scheme/api.rkt"
         "../../scheme-driver.rkt"
         (only-in "../../lang/rt/program.rkt" analyze-rt-runtime-program)
         (prefix-in rt-reader: "../../lang/rt/reader.rkt"))

(define-runtime-path repo-root "../../..")

(define (repo-file . parts)
  (apply build-path repo-root parts))

(define runtime-support-sources
  (map file->string
       (list (repo-file "runtime/rt/mem.rt")
             (repo-file "runtime/rt/rt.rt")
             (repo-file "runtime/rt/object.rt")
             (repo-file "runtime/scheme/abi.rt")
             (repo-file "runtime/scheme/meta.rt")
             (repo-file "runtime/scheme/trap.rt")
             (repo-file "runtime/scheme/gc.rt")
             (repo-file "runtime/scheme/objects.rt")
             (repo-file "runtime/scheme/numbers.rt")
             (repo-file "runtime/scheme/hash.rt")
             (repo-file "runtime/scheme/world_init.rt"))))

(define (run-qemu image tag)
  (define path
    (build-path (find-system-path 'temp-dir)
                (format "rt-compiler-scheme-syntax-~a.bin" tag)))
  (call-with-output-file path
    #:exists 'replace
    (lambda (out) (write-bytes (image->bytes image) out)))
  (define qemu-exe
    (or (find-executable-path "qemu-system-riscv64")
        (error 'qemu "qemu-system-riscv64 not found")))
  (define-values (proc stdout stdin stderr)
    (parameterize ([subprocess-group-enabled #t])
      (subprocess #f #f #f
                  qemu-exe
                  "-machine" "virt"
                  "-nographic"
                  "-bios" "none"
                  "-kernel" (path->string path))))
  (close-output-port stdin)
  (define out-box (box ""))
  (define done (make-semaphore))
  (thread (lambda ()
            (with-handlers ([exn? (lambda (_e) (void))])
              (let loop ()
                (define c (read-char stdout))
                (unless (eof-object? c)
                  (set-box! out-box (string-append (unbox out-box) (string c)))
                  (loop))))
            (semaphore-post done)))
  (define err-box (box ""))
  (define edone (make-semaphore))
  (thread (lambda ()
            (with-handlers ([exn? (lambda (_e) (void))])
              (let loop ()
                (define c (read-char stderr))
                (unless (eof-object? c)
                  (set-box! err-box (string-append (unbox err-box) (string c)))
                  (loop))))
            (semaphore-post edone)))
  (let loop ([n 0])
    (define o (unbox out-box))
    (unless (or (regexp-match? #rx"AOK" o)
                (regexp-match? #rx"TRAP" o)
                (regexp-match? #rx"STACK OVERFLOW" o)
                (>= n 120))
      (sleep 0.05)
      (loop (add1 n))))
  (when (eq? 'running (subprocess-status proc))
    (subprocess-kill proc #t))
  (subprocess-wait proc)
  (sync/timeout 5 (semaphore-peek-evt done))
  (sync/timeout 5 (semaphore-peek-evt edone))
  (string-append (unbox out-box) (unbox err-box)))

(define (compile-image src tag
                       #:runtime-sources [runtime-sources #f])
  (define c (compile-scheme-source src 'm
                                   #:expected (scheme-tag-fixnum 42)
                                   #:runtime-sources runtime-sources))
  (scheme-compilation-image c))

(define (check-program tag src)
  (define output
    (with-handlers ([exn:fail?
                     (lambda (e)
                       (error 'check-program
                              "~a compile failed: ~a\nsource:\n~a"
                              tag (exn-message e) src))])
      (run-qemu (compile-image src tag) tag)))
  (unless (regexp-match? #rx"AOK" output)
    (error 'check-program "~a failed: ~s" tag output)))

(define (check-stack-overflow tag src)
  (define c (compile-scheme-source src 'm #:expected #f))
  (define output (run-qemu (scheme-compilation-image c) tag))
  (unless (regexp-match? #rx"STACK OVERFLOW" output)
    (error 'check-stack-overflow "~a failed: ~s" tag output)))

(define (all-conditions->if conditions)
  (foldr (lambda (c acc) (format "(if ~a ~a 0)" c acc))
         "42"
         conditions))

;; ---------------------------------------------------------------------------
;; 1. reader literals, comments, brackets, escapes, unicode, nil vs ()

(define reader-conditions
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

(check-program
 "reader"
 (format "(module m scheme
            ; line comment
            #| outer #| nested |# block comment |#
            #;(define ignored 999)
            (define (main) ~a))"
         (all-conditions->if reader-conditions)))

;; ---------------------------------------------------------------------------
;; 2. core forms: if/begin/lambda/set!/quote/#%datum/#%app, shadowing

(define core-conditions
  '("(eq? ((lambda (x) (+ x 1)) 41) 42)"
    "(eq? ((lambda () 42)) 42)"
    "(= (multi 41) 42)"
    "(eq? (#%app + 40 2) 42)"
    "(eq? (#%datum 42) 42)"
    "(equal? (quote (1 2)) (list 1 2))"
    "(if 0 (if '() (if \"\" #t #f) #f) #f)"
    "(if #f #f #t)"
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
       (= (+ 1 2) 42))"))

(check-program
 "core-forms"
 (format "(module m scheme
            #;(define ignored 1)
            (define counter 40)
            (define (multi x) (box x) (+ x 1))
            (define (main) ~a))"
         (all-conditions->if core-conditions)))

;; ---------------------------------------------------------------------------
;; 3. prelude control/list/vector macros

(define prelude-conditions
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
    "(null? (list))"
    "(= (length (list 1 2 3)) 3)"
    "(= (vector-length (vector)) 0)"
    "(let ((v (vector 40 2)))
       (if (= (vector-ref v 0) 40) (= (vector-ref v 1) 2) #f))"
    "(equal? (list (vector 1 2) (list 3 4))
             (list (vector 1 2) (list 3 4)))"))

(check-program
 "prelude"
 (format "(module m scheme (define (main) ~a))"
         (all-conditions->if prelude-conditions)))

;; ---------------------------------------------------------------------------
;; 4. macros: syntax-rules, hygiene, syntax-case/with-syntax, phase values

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
         (all-conditions->if macro-conditions)))

;; ---------------------------------------------------------------------------
;; 5. record/type space, struct alias, module begin/replace/selectors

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

(check-program "module-syntax" module-src)

;; ---------------------------------------------------------------------------
;; 6. quasiquote/unquote/unquote-splicing and append/list/vector semantics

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
         (all-conditions->if quasi-conditions)))

;; ---------------------------------------------------------------------------
;; 7. compiler-managed scheme -> rt boundary with raw/fixnum/boolean/void

(define rt-boundary-demo
  "(module rt.syntaxdemo rt
     (require scheme.abi scheme.gc)
     (provide raw-id inc flip noop)
     (define (raw-id (b64 x)) b64 (return x))
     (define (inc (b64 x)) b64 (return (+ x 1)))
     (define (flip (b64 x)) b64
       (if (= x 0) (return 1) (return 0)))
     (define (noop) void (return))
     (boundary-export raw-id (raw) raw (leaf))
     (boundary-export inc (fixnum) fixnum (leaf))
     (boundary-export flip (boolean) boolean (leaf))
     (boundary-export noop () void (may-gc?)))")

(define boundary-src
  "(module m scheme
     (require rt.syntaxdemo)
     (define (main)
       (let ((p (cons 40 2))
             (x (raw-id (cons 40 2)))
             (v (inc 41))
             (b (flip #f)))
         (begin
           (noop)
           (if (pair? x)
               (if (= (+ (car x) (cdr x)) 42)
                   (if (= v 42)
                       (if b
                           (if (= (+ (car p) (cdr p)) 42) 42 0)
                           0)
                       0)
                   0)
               0)))))")

(define boundary-output
  (run-qemu
   (compile-image boundary-src "boundary"
                  #:runtime-sources
                  (cons rt-boundary-demo runtime-support-sources))
   "boundary"))
(unless (regexp-match? #rx"AOK" boundary-output)
  (error 'check-program "boundary failed: ~s" boundary-output))

;; ---------------------------------------------------------------------------
;; 8. fixed single stack overflow is a fatal diagnostic (no segment growth)

(check-stack-overflow
 "stack-overflow"
 "(module m scheme
    (define (sum n)
      (if (zero? n) 0 (+ n (sum (- n 1)))))
    (define (main) (sum 5000)))")

(printf "tests/scheme/syntax-qemu: ok\n")
