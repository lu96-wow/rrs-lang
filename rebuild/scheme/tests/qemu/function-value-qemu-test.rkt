#lang racket/base

;; First-class module function values:
;;   - named functions can be passed/returned/stored as closure values;
;;   - cached hidden closure globals give stable eq? identity;
;;   - provider modules materialize a function-value closure when only an
;;     importer references the function as a value;
;;   - cached closures survive moving GC and have valid code-desc metadata.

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
  (define forms (read-program-string src))
  (define program (expand-program forms #:scope-world world))
  (analyze-scheme-program program (entry-module entry)
                          #:scope-world world))

(define (find-fun core label)
  (findf (lambda (f) (equal? label (core-fun-label f)))
         (core-module-funs core)))

(define (run-qemu image tag)
  (define path
    (build-path (find-system-path 'temp-dir)
                (format "lang-scheme-funval-~a.bin" tag)))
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
                (>= n 60))
      (sleep 0.05)
      (loop (add1 n))))
  (when (eq? 'running (subprocess-status proc))
    (subprocess-kill proc #t))
  (subprocess-wait proc)
  (sync/timeout 5 (semaphore-peek-evt done))
  (unbox out-box))

(define (check-program tag src)
  (define comp
    (with-handlers ([exn:fail?
                     (lambda (e)
                       (error 'check-program "~a compile failed: ~a"
                              tag (exn-message e)))])
      (compile-scheme-source src 'm #:expected (scheme-tag-fixnum 42))))
  (check-equal? (verify-core (scheme-compilation-core-module comp)) '())
  (define output (run-qemu (scheme-compilation-image comp) tag))
  (unless (regexp-match? #rx"AOK" output)
    (error 'check-program "~a failed: ~s" tag output)))

(define (check-trap tag src)
  (define comp (compile-scheme-source src 'm #:expected #f))
  (check-equal? (verify-core (scheme-compilation-core-module comp)) '())
  (define output (run-qemu (scheme-compilation-image comp) tag))
  (unless (regexp-match? #rx"TRAP" output)
    (error 'check-trap "~a failed: ~s" tag output)))

;; ---------------------------------------------------------------------------
;; frontend: hidden function-value cell only when referenced as a value

(define direct-src
  "(module m scheme
     (define (helper x) x)
     (define (main) (helper 42)))")
(define-values (direct-a direct-d) (analyze-multi direct-src 'm))
(check-equal? (diag-msgs direct-d) '())
(check-false
 (ormap (lambda (g)
          (equal? (core-global-label g)
                  '(%scheme-runtime fun-value m helper)))
        (core-module-globals (scheme-program-analysis-core-module direct-a))))
(check-false (find-fun (scheme-program-analysis-core-module direct-a)
                       '(m #%module-init)))

(define value-src
  "(module m scheme
     (define (helper x) x)
     (define saved helper)
     (define (main) (saved 42)))")
(define-values (value-a value-d) (analyze-multi value-src 'm))
(check-equal? (diag-msgs value-d) '())
(define value-core (scheme-program-analysis-core-module value-a))
(check-not-false
 (ormap (lambda (g)
          (equal? (core-global-label g)
                  '(%scheme-runtime fun-value m helper)))
        (core-module-globals value-core)))
(define value-init (find-fun value-core '(m #%module-init)))
(check-not-false value-init)

;; provider materializes helper even though only app references it as a value
(define provider-src
  "(module lib scheme
     (define (helper x) (+ x 1))
     (provide helper))
   (module app scheme
     (require lib)
     (define (call1 f x) (f x))
     (define (main) (call1 helper 41)))")
(define-values (provider-a provider-d) (analyze-multi provider-src 'app))
(check-equal? (diag-msgs provider-d) '())
(define provider-core (scheme-program-analysis-core-module provider-a))
(check-not-false
 (ormap (lambda (g)
          (equal? (core-global-label g)
                  '(%scheme-runtime fun-value lib helper)))
        (core-module-globals provider-core)))
(check-not-false (find-fun provider-core '(lib #%module-init)))

;; primitive value refs synthesize module-local wrapper globals; direct calls do not
(define prim-direct-src
  "(module m scheme
     (define (main) (+ 40 2)))")
(define-values (pdirect-a pdirect-d) (analyze-multi prim-direct-src 'm))
(check-equal? (diag-msgs pdirect-d) '())
(check-false
 (ormap (lambda (g)
          (equal? (core-global-label g) '(m %prim-value +)))
        (core-module-globals (scheme-program-analysis-core-module pdirect-a))))
(define prim-value-src
  "(module m scheme
     (define saved +)
     (define (main) (saved 40 2)))")
(define-values (pvalue-a pvalue-d) (analyze-multi prim-value-src 'm))
(check-equal? (diag-msgs pvalue-d) '())
(define pvalue-core (scheme-program-analysis-core-module pvalue-a))
(check-not-false
 (ormap (lambda (g)
          (equal? (core-global-label g) '(m %prim-value +)))
        (core-module-globals pvalue-core)))
(check-not-false (find-fun pvalue-core '(m #%module-init)))

;; ---------------------------------------------------------------------------
;; QEMU end-to-end

(check-program
 "funval-call"
 "(module m scheme
    (define (add1 x) (+ x 1))
    (define (call1 f x) (f x))
    (define (main) (call1 add1 41)))")

(check-program
 "funval-return"
 "(module m scheme
    (define (add1 x) (+ x 1))
    (define (get-add) add1)
    (define (main) ((get-add) 41)))")

(check-program
 "funval-identity"
 "(module m scheme
    (define (id x) x)
    (define alias id)
    (define (main)
      (let ((local id))
        (if (eq? id id)
            (if (eq? id alias)
                (if (eq? id local)
                    (if (eq? id (begin id)) 42 0)
                    0)
                0)
            0))))")

(check-program
 "funval-gc"
 "(module m scheme
    (define (add1 x) (+ x 1))
    (define (churn n)
      (if (zero? n) 0
          (begin (box n) (box (+ n 1)) (box (+ n 2)) (box (+ n 3))
                 (box (+ n 4)) (box (+ n 5)) (box (+ n 6)) (box (+ n 7))
                 (churn (- n 1)))))
    (define holder (vector add1 (lambda (x) (+ x 2)) 0))
    (define (main)
      (begin
        (churn 300)
        (vector-set! holder 2 (+ (churn 200) 0))
        (if (eq? (vector-ref holder 0) add1)
            (if (= ((vector-ref holder 0) 40) 41)
                (if (= ((vector-ref holder 1) 39) 41)
                    (+ ((vector-ref holder 0) 40) 1)
                    0)
                0)
            0))))")

(check-program
 "funval-cross-module"
 "(module lib scheme
    (define (helper x) (+ x 1))
    (provide helper))
   (module m scheme
    (require lib)
    (define (call1 f x) (f x))
    (define saved helper)
    (define (main)
      (if (eq? saved helper)
          (call1 helper 41)
          0)))")

(check-program
 "funval-predicate"
 "(module m scheme
    (define (id x) x)
    (define (main)
      (if (procedure? id)
          (if (procedure? (lambda (x) x))
              (if (procedure? 0)
                  0
                  (if (procedure? \"x\")
                      0
                      42))
              0)
          0)))")

(check-program
 "funval-local-and-rest"
 "(module m scheme
    (define (add1 x) (+ x 1))
    (define (call1 f x) (f x))
    (define (wrap f) (lambda (x) (f x)))
    (define (main)
      (let ((g (wrap add1)))
        (g 41))))")

(check-program
 "primitive-values"
 "(module m scheme
    (define (call2 f a b) (f a b))
    (define saved (vector cons + hash-ref))
    (define (churn n)
      (if (zero? n) 0
          (begin (box n) (box (+ n 1)) (box (+ n 2)) (box (+ n 3))
                 (churn (- n 1)))))
    (define (main)
      (churn 300)
      (if (and (procedure? +)
               (procedure? cons)
               (procedure? hash)
               (procedure? hash-ref)
               (procedure? void)
               (procedure? apply)
               (= (+ 20 22) 42)
               (= (+ 1 2 3 36) 42)
               (= (+ 42) 42)
               (= (+) 0)
               (= (* 2 3 7) 42)
               (= (*) 1)
               (= (- 50 8) 42)
               (= (- 43 1) 42)
               (= (- -42) 42)
               (< 1 2 3)
               (not (< 1 3 2))
               (= (fx+ 20 22) 42)
               (= (fxand -1 43) 43)
               (= (call2 + 20 22) 42)
               (= (apply + (list 1 2 3 36)) 42)
               (= (apply + 20 (list 22)) 42)
               (= (let ((ap apply)) (ap + (list 1 2 39))) 42)
               (= (min 50 42 44) 42)
               (= (max 1 42 2) 42)
               (= (car ((vector-ref saved 0) 42 0)) 42)
               (= (hash-ref (hash) \'a 42) 42)
               (= (hash-ref (hash \'a 42) \'a) 42)
               (= (hash-ref (hash \'a 1 \'b 42) \'b) 42)
               (= (hash-ref (hasheq \'a 1 \'b 42) \'b) 42)
               (= (hash-ref (hasheqv 1 1 2 42) 2) 42)
               (= (call2 hash-ref (hash \'a 42) \'a) 42)
               (= (hash-length ((lambda (f) (f)) make-hash)) 0)
               (= ((lambda (f) (f (hash \'a 42) \'a 0)) hash-ref) 42)
               (void? ((lambda (v) (v 1 2)) void))
               (equal? (void 1 2) (void)))
          42
          0)))")

(check-program
 "apply-continuation"
 "(module m scheme
    (define (main)
      (if (= (call/cc (lambda (k) (apply k (list 42)))) 42)
          (if (void? (call/cc (lambda (k) (apply k \'()))))
              42
              0)
          0)))")

(check-trap
 "apply-continuation-too-many"
 "(module m scheme
    (define (main)
      (call/cc (lambda (k) (apply k (list 1 2))))))")

(printf "tests/scheme/function-value-qemu: ok\n")
