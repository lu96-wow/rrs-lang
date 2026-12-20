#lang racket/base

;; Top-level driver smoke test: source -> frontend -> backend -> relax/image.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/path
         "../../compiler/backend/api.rkt"
         "../../frontend/api.rkt"
         "../../compiler/driver/driver.rkt")

(define src
  "(module m rt
     (define (s64 g) (+ 1 2))
     (define (main) s64 (return g))
     (provide main))")

(define c (compile-rt-source src 'driver-test.rt))
(check-true (compilation? c))
(check-equal? (compilation-module-path c) 'm)
(check-equal? (entry-function-label (compilation-entry-function c)) '(m main))
(check-equal? (verify-core (compilation-core-module c)) '())
(check-true (asm? (compilation-asm c)))
(check-true (image? (compilation-image c)))
(check-true (> (bytes-length (image->bytes (compilation-image c))) 0))
(define image (compilation-image c))
(define symbols (image-symbols image))
(check-not-false (assoc '(boot) symbols))
(check-not-false (assoc '(#%image-init) symbols))
(check-not-false (assoc '(m main) symbols))
(check-not-false (assoc '(__init) symbols))
(check-not-false (assoc '(init-desc) symbols))

;; rt-entry images use the same named-section world-artifact/linker path.
(define section-names (map car (image-segments image)))
(for ([name (in-list '(boot rt-text rt-data rt-rodata boundary-rodata
                       world-context rt-stack rt-arena))])
  (check-true (and (memq name section-names) #t)
              (format "missing rt image section ~a" name)))
(check-equal? (image-entry image) (cadr (assoc '(boot) symbols)))

;; The rt world artifact carries init-desc with entry-world = rt (1), and can
;; be serialized and linked independently.
(define rt-world (compile-rt-source-world src 'driver-test.rt))
(check-true (world-artifact? rt-world))
(check-equal? (world-artifact-world rt-world) 'rt)
(define boot-section
  (findf (lambda (sec) (eq? (section-name sec) 'boot))
         (world-artifact-sections rt-world)))
(check-not-false boot-section)
(check-equal? (asm-label-name (car (section-items boot-section))) 'boot)
(define boundary-section
  (findf (lambda (sec) (eq? (section-name sec) 'boundary-rodata))
         (world-artifact-sections rt-world)))
(check-not-false boundary-section)
(define boundary-items (section-items boundary-section))
(check-equal? (asm-label-name (car boundary-items)) 'init-desc)
(check-equal? (cadr boundary-items) (list 'value 8 1))
(check-equal? (world-artifact-link-abi rt-world) 1)
(check-equal? (world-artifact-imports rt-world) '())
(define main-export
  (findf (lambda (e) (equal? (export-symbol e) '(m main)))
         (world-artifact-exports rt-world)))
(check-not-false main-export)
(check-equal? (export-kind main-export) 'code)
(check-true (> (code-abi-frame-size (export-abi main-export)) 0))
(check-equal? (code-abi-header (export-abi main-export)) 24)
(check-equal? (code-abi-ret (export-abi main-export))
              '(ret (kind raw) (width 8)))
(define rt-world-path
  (build-path (find-system-path 'temp-dir) "compiler-driver-test.world"))
(write-world-artifact-file rt-world rt-world-path)
(check-equal? (read-world-artifact-file rt-world-path) rt-world)
(delete-file rt-world-path)
(define linked (link-world-artifacts (list rt-world) #:entry-label 'boot))
(check-equal? (image->bytes linked) (image->bytes image))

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
