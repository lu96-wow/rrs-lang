#lang racket/base

;; Top-level driver smoke test: source -> frontend -> backend -> relax/image.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/path
         "../../core/api.rkt"
         "../../lang/rt/api.rkt"
         "../../driver.rkt")

(define src
  "(module m rt
     (define-var (s64 g) (+ 1 2))
     (define-fun (main ()) s64 (return g))
     (provide main))")

(define c (compile-rt-source src 'driver-test.rt))
(check-true (compilation? c))
(check-equal? (compilation-module-path c) 'm)
(check-equal? (entry-function-label (compilation-entry-function c)) '(m main))
(check-equal? (verify-core (compilation-core-module c)) '())
(check-true (asm? (compilation-asm c)))
(check-true (image? (compilation-image c)))
(check-true (> (bytes-length (image->bytes (compilation-image c))) 0))
(check-not-false (assoc '(boot) (image-symbols (compilation-image c))))
(check-not-false (assoc '(#%image-init) (image-symbols (compilation-image c))))
(check-not-false (assoc '(m main) (image-symbols (compilation-image c))))

;; file entry + image writing
(define temp-src
  (build-path (find-system-path 'temp-dir) "compiler-driver-test.rt"))
(define temp-bin
  (build-path (find-system-path 'temp-dir) "compiler-driver-test.bin"))
(call-with-output-file temp-src #:exists 'replace
  (lambda (out) (display src out)))
(define fc (compile-rt-file temp-src))
(check-true (compilation? fc))
(write-image! (compilation-image fc) temp-bin)
(check-true (> (file-size temp-bin) 0))
(delete-file temp-src)
(delete-file temp-bin)

;; printable result view
(check-true (pair? (compilation->datum c)))

;; compilation is deterministic across repeated calls in one process: no shared
;; scope/key/symbol counters or retained scope tables leak between sessions.
(define c2 (compile-rt-source src 'driver-test.rt))
(check-equal? (compilation-core-module c2) (compilation-core-module c))
(check-equal? (compilation-final-module c2) (compilation-final-module c))
(check-equal? (compilation->datum c2) (compilation->datum c))

(printf "tests/driver/driver: ok\n")
