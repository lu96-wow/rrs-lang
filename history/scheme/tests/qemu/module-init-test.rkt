#lang racket/base

;; Scheme module initialization and compiler-generated __scheme-start wrapper.
;;
;; Covers provider-first module init order, arbitrary global initializer
;; expressions, GC-safe uninitialized global roots, closure globals, and the
;; boot entry path through __scheme-start -> module inits -> user entry.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/list
         racket/path
         racket/port
         "../../../rt/compiler/common/api.rkt"
         "../../../rt/compiler/common/diagnostic.rkt"
         "../../../rt/compiler/macro/api.rkt"
         "../../../rt/compiler/core/api.rkt"
         "../../compiler/api.rkt"
         "../../compiler/driver.rkt")

(define (diag-msgs ds) (map diagnostic-msg ds))

(define (analyze-multi src entry)
  (define world (make-scope-world))
  (define program
    (expand-program (read-program-string src) #:scope-world world))
  (analyze-scheme-program program (entry-module entry)
                          #:scope-world world))

(define (find-fun core label)
  (findf (lambda (f) (equal? label (core-fun-label f)))
         (core-module-funs core)))

(define (start-init-call-labels start-fun)
  (for/list ([instr (in-list (core-fun-instrs start-fun))]
             #:when (eq? (core-instr-op instr) 'call))
    (core-operand-code-label (list-ref (core-instr-args instr) 1))))

(define (start-tailcall-label start-fun)
  (define term
    (for/first ([b (in-list (core-fun-blocks start-fun))]
                #:when (eq? (core-instr-op (core-block-term b)) 'tailcall))
      (core-block-term b)))
  (and term (core-operand-code-label (first (core-instr-args term)))))

(define (run-qemu image tag)
  (define path
    (build-path (find-system-path 'temp-dir)
                (format "lang-scheme-modinit-~a.bin" tag)))
  (call-with-output-file path #:exists 'replace
    (lambda (out) (write-bytes (image->bytes image) out)))
  (define qemu-exe
    (or (find-executable-path "qemu-system-riscv64")
        (error 'qemu "qemu-system-riscv64 not found")))
  (define-values (proc stdout stdin stderr)
    (parameterize ([subprocess-group-enabled #t])
      (subprocess #f #f #f qemu-exe
                  "-machine" "virt" "-nographic" "-bios" "none"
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
  (let loop ([n 0])
    (define o (unbox out-box))
    (unless (or (regexp-match? #rx"AOK" o)
                (regexp-match? #rx"TRAP" o)
                (>= n 40))
      (sleep 0.05)
      (loop (add1 n))))
  (when (eq? 'running (subprocess-status proc))
    (subprocess-kill proc #t))
  (subprocess-wait proc)
  (sync/timeout 5 (semaphore-peek-evt done))
  (unbox out-box))

;; ---------------------------------------------------------------------------
;; no globals: __scheme-start still wraps the entry with a direct tailcall

(define-values (plain-a plain-d)
  (analyze-multi
   "(module m scheme (define (main) 42))" 'm))
(check-equal? (diag-msgs plain-d) '())
(define plain-core (scheme-program-analysis-core-module plain-a))
(check-equal? (verify-core plain-core) '())
(check-equal? (scheme-program-analysis-start-label plain-a) '__scheme-start)
(check-false (find-fun plain-core '(m #%module-init)))
(define plain-start (find-fun plain-core '__scheme-start))
(check-not-false plain-start)
(check-equal? (start-init-call-labels plain-start) '())
(check-equal? (start-tailcall-label plain-start) '(m main))

;; ---------------------------------------------------------------------------
;; multi-module non-literal globals: provider-first init, source order,
;; closure global, GC during later global init with uninitialized roots safe

(define init-src
  "(module lib scheme
     (define x (box 0))
     (define (inc!)
       (begin (set-box! x (+ (unbox x) 1)) (unbox x)))
     (provide x inc!))
   (module app scheme
     (require lib)
     (define a (inc!))
     (define add40 (let ((n 40)) (lambda (x) (+ x n))))
     (define (churn n)
       (if (zero? n) 0
           (begin (box n) (box (+ n 1)) (box (+ n 2)) (box (+ n 3))
                  (box (+ n 4)) (box (+ n 5)) (box (+ n 6)) (box (+ n 7))
                  (churn (- n 1)))))
     (define later (begin (churn 200) a))
     (define unused-later #f)
     (define (main) (+ (add40 1) later)))")

(define-values (init-a init-d) (analyze-multi init-src 'app))
(check-equal? (diag-msgs init-d) '())
(define init-core (scheme-program-analysis-core-module init-a))
(check-equal? (verify-core init-core) '())
(define lib-init (find-fun init-core '(lib #%module-init)))
(define app-init (find-fun init-core '(app #%module-init)))
(define start-fun (find-fun init-core '__scheme-start))
(check-not-false lib-init)
(check-not-false app-init)
(check-not-false start-fun)
(check-equal? (start-init-call-labels start-fun)
              '((lib #%module-init) (app #%module-init)))
(check-equal? (start-tailcall-label start-fun) '(app main))

;; Every user global cell starts as the safe immediate `undefined`; the module
;; init function fills it in source order.
(for ([label (in-list '((lib x) (app a) (app add40) (app later)
                        (app unused-later)))])
  (define g (findf (lambda (g) (equal? label (core-global-label g)))
                   (core-module-globals init-core)))
  (check-not-false g)
  (check-equal? (core-global-init g) (core-i scheme-imm-undefined)))

;; The module init function body contains global-set stores in source order.
(define app-init-labels
  (for/list ([instr (in-list (core-fun-instrs app-init))]
             #:when (eq? (core-instr-op instr) 'global-set))
    (core-operand-global-label (list-ref (core-instr-args instr) 0))))
(check-equal? app-init-labels
              '((app a) (app add40) (app later) (app unused-later)))

;; ---------------------------------------------------------------------------
;; QEMU: lib box + inc! initialized before app; closure global; GC during
;; `later` initializer; __scheme-start drives init then main.

(define comp
  (compile-scheme-source init-src 'module-init
                         #:expected (scheme-tag-fixnum 42)))
(check-equal? (scheme-compilation-entry comp) '(app main))
(check-equal? (verify-core (scheme-compilation-core-module comp)) '())
(define image (scheme-compilation-image comp))
(define syms (image-symbols image))
(check-not-false (assoc '(__scheme-start) syms))
(check-not-false (assoc '(lib #%module-init) syms))
(check-not-false (assoc '(app #%module-init) syms))
(check-regexp-match #rx"AOK" (run-qemu image "run"))

;; ---------------------------------------------------------------------------
;; entry wrapper requires a zero-argument entry function

(define-values (bad-a bad-d)
  (analyze-multi "(module m scheme (define (main x) x))" 'm))
(check-false bad-a)
(check-true (ormap (lambda (s)
                     (regexp-match? #rx"entry function must take no parameters" s))
                   (diag-msgs bad-d)))

;; ---------------------------------------------------------------------------
;; module-body expressions evaluate for effect in source order

(define top-expr-src
  "(module m scheme
     (define n (box 0))
     (set-box! n (early 1))
     (define (early x) (+ x 1))
     (set-box! n (+ (unbox n) 40))
     (define after (unbox n))
     (define (main) after))")

(define-values (top-a top-d) (analyze-multi top-expr-src 'm))
(check-equal? (diag-msgs top-d) '())
(define top-core (scheme-program-analysis-core-module top-a))
(check-equal? (verify-core top-core) '())
(define top-init (find-fun top-core '(m #%module-init)))
(check-not-false (findf (lambda (g)
                          (equal? (core-global-label g) '(m %top-expr 0)))
                        (core-module-globals top-core)))
(check-not-false (findf (lambda (g)
                          (equal? (core-global-label g) '(m %top-expr 1)))
                        (core-module-globals top-core)))
(define top-init-labels
  (for/list ([instr (in-list (core-fun-instrs top-init))]
             #:when (eq? (core-instr-op instr) 'global-set))
    (core-operand-global-label (list-ref (core-instr-args instr) 0))))
(check-equal? top-init-labels
              '((m n) (m %top-expr 0) (m %top-expr 1) (m after)))
(define top-comp
  (compile-scheme-source top-expr-src 'top-expr
                         #:expected (scheme-tag-fixnum 42)))
(check-regexp-match #rx"AOK"
                    (run-qemu (scheme-compilation-image top-comp) "top-expr"))

(printf "tests/scheme/module-init: ok\n")
