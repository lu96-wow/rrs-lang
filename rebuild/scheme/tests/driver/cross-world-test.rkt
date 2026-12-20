#lang racket/base

;; Mixed-language source + explicit L2 boundary manifest test:
;;   - user rt module and scheme module in one source;
;;   - driver compiles rt runtime + user rt module into rt world;
;;   - user scheme->rt calls lower through explicit L2 manifest entries;
;;   - resulting two-world image runs under QEMU.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/path
         racket/port
         racket/file
         racket/string
         "../../../rt/compiler/core/api.rkt"
         "../../compiler/api.rkt")

(define source
  "(module rt.demo rt
     (provide inc id)
     (define (inc (b64 x)) b64 (return (+ x 1)))
     (define (id (b64 x) (b64 bstate)) b64 (return x)))
   (module m scheme
     (require rt.demo)
     (define (main)
       (if (= (inc 41) 42) (id 42) 0))
     (provide main))")

(define manifest
  (make-scheme-boundary-manifest
   (list (make-boundary-entry '(rt.demo inc) '(fixnum) 'fixnum #f '(leaf))
         (make-boundary-entry '(rt.demo id) '(fixnum) 'fixnum 1 '(may-gc?)))))

(define c (compile-scheme-source source 'm
                                 #:rt-manifests (hash 'rt.demo manifest)
                                 #:expected (scheme-tag-fixnum 42)))
(check-equal? (scheme-compilation-entry c) '(m main))
(check-equal? (verify-core (scheme-compilation-core-module c)) '())
(check-not-false
 (ormap (lambda (e)
          (equal? (export-symbol e) '(rt.demo inc)))
        (scheme-compilation-rt-abi c)))

(define (run-qemu image)
  (define path
    (build-path (find-system-path 'temp-dir) "lang-scheme-cross-world.bin"))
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
                (define ch (read-char stdout))
                (unless (eof-object? ch)
                  (set-box! out-box (string-append (unbox out-box) (string ch)))
                  (loop))))
            (semaphore-post done)))
  (let loop ([n 0])
    (define o (unbox out-box))
    (unless (or (regexp-match? #rx"OK" o)
                (regexp-match? #rx"TRAP" o)
                (>= n 100))
      (sleep 0.05)
      (loop (add1 n))))
  (when (eq? 'running (subprocess-status proc))
    (subprocess-kill proc #t))
  (subprocess-wait proc)
  (sync/timeout 5 (semaphore-peek-evt done))
  (unbox out-box))

(check-regexp-match #rx"AOK" (run-qemu (scheme-compilation-image c)))

;; A scheme require of an rt module without an L2 manifest must fail to resolve
;; its boundary entry at compile time.
(check-exn exn:fail?
  (lambda ()
    (compile-scheme-source source 'm #:expected (scheme-tag-fixnum 42))))

(printf "tests/driver/cross-world: ok\n")
