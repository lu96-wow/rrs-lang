#lang racket/base

;; Scheme interned symbols: quote datum constants, canonical string->symbol,
;; symbol->string, symbol-keyed hash tables, cross-module identity, and GC
;; survival through moving collections.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/path
         "../../../rt/compiler/common/api.rkt"
         "../../../rt/compiler/common/diagnostic.rkt"
         "../../../rt/compiler/macro/api.rkt"
         "../../../rt/compiler/core/api.rkt"
         "../../compiler/api.rkt"
         "../../compiler/driver.rkt")

(define (compile-scheme-image src expected-tagged)
  (define c (compile-scheme-source src 'symbol #:expected expected-tagged))
  (scheme-compilation-image c))

(define (run-qemu image tag)
  (define path
    (build-path (find-system-path 'temp-dir)
                (format "rt-compiler-scheme-symbol-qemu-~a.bin" tag)))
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
  (let loop ([n 0])
    (define o (unbox out-box))
    (unless (or (regexp-match? #rx"OK" o)
                (regexp-match? #rx"TRAP" o)
                (>= n 80))
      (sleep 0.05)
      (loop (add1 n))))
  (when (eq? 'running (subprocess-status proc))
    (subprocess-kill proc #t))
  (subprocess-wait proc)
  (sync/timeout 5 (semaphore-peek-evt done))
  (unbox out-box))

(define (check-program tag src)
  (define output
    (run-qemu (compile-scheme-image src (scheme-tag-fixnum 42)) tag))
  (unless (regexp-match? #rx"AOK" output)
    (error 'check-program "~a failed: ~s" tag output)))

(define (check-trap tag src)
  (define output (run-qemu (compile-scheme-image src #f) tag))
  (check-regexp-match #rx"TRAP" output))

;; Frontend/core: quote symbols produce hidden constant globals and a module
;; initializer even when the module has no user globals.
(define (analyze-scheme src)
  (define world (make-scope-world))
  (define program (expand-program (read-program-string src) #:scope-world world))
  (define mm (program-module program 'm))
  (analyze-scheme-module mm #:scope-world world))

(define-values (sym-a sym-d)
  (analyze-scheme
   "(module m scheme
      (define (main) (if (eq? 'foo 'bar) 0 42)))"))
(check-equal? (map diagnostic-msg sym-d) '())
(define sym-core (s-analysis-core sym-a))
(check-equal? (verify-core sym-core) '())
(check-not-false
 (findf (lambda (g) (equal? (core-global-label g) '(m %const 0)))
        (core-module-globals sym-core)))
(check-not-false
 (findf (lambda (g) (equal? (core-global-label g) '(m %const 1)))
        (core-module-globals sym-core)))
(check-not-false
 (findf (lambda (f) (equal? (core-fun-label f) '(m #%module-init)))
        (core-module-funs sym-core)))

;; quote symbol predicate, identity, and nil vs ()
(check-program "quote-basic"
 "(module m scheme
    (define (main)
      (if (symbol? 'foo)
          (if (eq? 'foo 'foo)
              (if (eq? 'foo 'bar)
                  0
                  (if (symbol? 'nil)
                      (if (null? 'nil)
                          0
                          (if (null? '())
                              42
                              0))
                      0))
              0)
          0)))")

;; symbol->string returns the exact immutable UTF-8 name
(check-program "to-string"
 "(module m scheme
    (define (main)
      (let ((s (symbol->string 'foo)))
        (if (string? s)
            (if (= (string-length s) 3)
                (if (eq? (string-ref s 0) #\\f)
                    (if (eq? (string-ref s 1) #\\o)
                        (if (eq? (string-ref s 2) #\\o)
                            (if (string=? s
                                          (string-append
                                           (make-string 1 #\\f)
                                           (string-append
                                            (make-string 1 #\\o)
                                            (make-string 1 #\\o))))
                                42
                                0)
                            0)
                        0)
                    0)
                0)
            0))))")

;; escaped/empty/unicode symbol names and string->symbol canonicalization
(check-program "intern"
 "(module m scheme
    (define (main)
      (let ((a 'foo)
            (b (string->symbol (symbol->string 'foo)))
            (c (string->symbol
                (string-append (make-string 1 #\\f)
                               (string-append
                                (make-string 1 #\\o)
                                (make-string 1 #\\o))))))
        (if (eq? a b)
            (if (eq? b c)
                (if (eq? '|a b| (string->symbol (symbol->string '|a b|)))
                    (if (= (string-length (symbol->string '|a b|)) 3)
                        (if (= (string-length (symbol->string '||)) 0)
                            42
                            0)
                        0)
                    0)
                0)
            0))))")

;; symbol-keyed hashes use canonical identity and the cached symbol hash
(check-program "hash"
 "(module m scheme
    (define (main)
      (let ((h (hash 'foo 40 'bar 2))
            (he (hasheq 'foo 40 'bar 2))
            (hv (hasheqv 'foo 40 'bar 2))
            (k (string->symbol (symbol->string 'foo))))
        (if (= (hash-ref h k) 40)
            (if (= (hash-ref he k) 40)
                (if (= (hash-ref hv k) 40)
                    (if (hash-has-key? h 'bar)
                        (if (hash-has-key? h 'missing)
                            0
                            (+ (hash-ref h k) (hash-ref he 'bar)))
                        0)
                    0)
                0)
            0))))")

;; cross-module quoted symbols canonicalize to the same object
(check-program "multi"
 "(module lib scheme
    (define (get) 'shared)
    (provide get))
  (module app scheme
    (require lib)
    (define here 'shared)
    (define (main)
      (if (eq? (get) here)
          (if (eq? (get) 'shared)
              42
              0)
          0)))")

;; moving GC preserves the intern table, constant globals, symbol names, and
;; dynamically created symbols; existing/new lookups stay canonical
(check-program "gc"
 "(module m scheme
    (define (churn n)
      (if (zero? n)
          0
          (begin
            (cons n n)
            (vector 1 2 3 4)
            (make-string 2 #\\x)
            (make-bytes 6 3)
            (churn (- n 1)))))
    (define kept 'foo)
    (define (main)
      (let ((dyn (string->symbol
                  (string-append (make-string 1 #\\d)
                                 (make-string 1 #\\y)))))
        (begin
          (churn 120)
          (if (eq? kept 'foo)
              (if (eq? dyn (string->symbol (symbol->string dyn)))
                  (if (= (string-length (symbol->string dyn)) 2)
                      (if (eq? (hash-ref (hash dyn 40 'foo 2) 'foo) 2)
                          (+ (hash-ref (hash dyn 40 'foo 2) dyn)
                             (hash-ref (hash dyn 40 'foo 2) 'foo))
                          0)
                      0)
                  0)
              0)))))")

;; non-string argument traps
(check-trap "trap"
 "(module m scheme
    (define (main) (string->symbol 42)))")

(printf "tests/scheme/symbol-qemu: ok\n")
