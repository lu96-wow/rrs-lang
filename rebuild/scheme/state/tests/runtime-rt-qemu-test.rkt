#lang racket/base

;; Runtime .rt slice test: standalone scheme runtime/state .rt modules compiled
;; by the rt pipeline and executed as a raw rt program under QEMU.
;; Covers init, raw bump alloc, semispace GC (control objects, stack/global
;; roots), segment alloc/init/copy, and fixed-register context save.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/path
         racket/port
         racket/string
         racket/runtime-path
         "../../../rt/compiler/common/api.rkt"
         "../../../rt/compiler/common/error.rkt"
         "../../../rt/compiler/driver/driver.rkt"
         "../../../rt/frontend/api.rkt"
         "../../../rt/compiler/core/api.rkt")

(define-runtime-path here ".")
(define rebuild-root (simplify-path (build-path here 'up 'up 'up)))

(define (rebuild-file . parts)
  (apply build-path rebuild-root parts))

(define runtime-files
  (list (rebuild-file "rt" "runtime" "mem.rt")
        (rebuild-file "rt" "runtime" "object.rt")
        (rebuild-file "rt" "runtime" "rt.rt")
        (rebuild-file "scheme" "state" "runtime" "state-abi.rt")
        (rebuild-file "scheme" "state" "runtime" "context.rt")
        (rebuild-file "scheme" "state" "runtime" "init.rt")
        (rebuild-file "scheme" "state" "runtime" "alloc.rt")
        (rebuild-file "scheme" "state" "runtime" "segment.rt")
        (rebuild-file "scheme" "runtime" "trap.rt")
        (rebuild-file "scheme" "state" "runtime" "gc.rt")
        (rebuild-file "scheme" "runtime" "numbers.rt")
        (rebuild-file "scheme" "runtime" "hash.rt")
        (rebuild-file "scheme" "runtime" "objects.rt")
        (rebuild-file "scheme" "state" "runtime" "world_init.rt")))

(define fixture-file (build-path here "runtime-rt-fixture.rt"))

(define (compile-runtime-image)
  (define source
    (string-append (file->string fixture-file)
                   "\n"
                   (string-join (map file->string runtime-files) "\n")
                   "\n"))
  (define c (compile-rt-source source 'scheme-runtime-rt #:image-init? #f))
  (check-equal? (entry-function-label (compilation-entry-function c))
                '(rtest main))
  (compilation-image c))

(define (run-qemu image)
  (define path
    (build-path (find-system-path 'temp-dir) "rt-compiler-scheme-rt-runtime.bin"))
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
    (unless (or (regexp-match? #rx"OK" o)
                (regexp-match? #rx"TRAP" o)
                (>= n 60))
      (sleep 0.05)
      (loop (add1 n))))
  (when (eq? 'running (subprocess-status proc))
    (subprocess-kill proc #t))
  (subprocess-wait proc)
  (sync/timeout 5 (semaphore-peek-evt done))
  (sync/timeout 5 (semaphore-peek-evt edone))
  (string-append (unbox out-box) (unbox err-box)))

(define output (run-qemu (compile-runtime-image)))
(check-false (regexp-match? #rx"!" output) (format "failed check output: ~a" output))
(check-regexp-match #rx"ABCDEFGHJKLMIJNOPOK" output)

(printf "tests/state/runtime-rt-qemu: ok\n")
