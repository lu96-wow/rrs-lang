#lang racket/base

;; RB1 rt runtime stress test:
;;   - mixed-object graph over 50 full-heap semispace GC cycles
;;   - active/frozen segmented stacks, underflow crossing, segment.owner
;;   - exact copied bytes, dead/raw slot non-retention, raw string/foreign tag
;;   - compiled through unchanged rt pipeline and executed under QEMU

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/path
         racket/port
         racket/string
         racket/runtime-path
         "../../common/api.rkt"
         "../../common/error.rkt"
         "../../driver.rkt"
         "../../lang/rt/api.rkt"
         "../../core/api.rkt")

(define-runtime-path repo-root "../../..")

(define (repo-file . parts)
  (apply build-path repo-root parts))

(define runtime-files
  (list (repo-file "runtime/rt/mem.rt")
        (repo-file "runtime/rt/object.rt")
        (repo-file "runtime/rt/rt.rt")
        (repo-file "runtime/scheme/abi.rt")
        (repo-file "runtime/scheme/context.rt")
        (repo-file "runtime/scheme/init.rt")
        (repo-file "runtime/scheme/alloc.rt")
        (repo-file "runtime/scheme/segment.rt")
        (repo-file "runtime/scheme/meta.rt")
        (repo-file "runtime/scheme/trap.rt")
        (repo-file "runtime/scheme/gc.rt")))

(define fixture-file
  (repo-file "compiler/tests/scheme/runtime-rt-stress-fixture.rt"))

(define (compile-runtime-image)
  (define source
    (string-append (file->string fixture-file)
                   "\n"
                   (string-join (map file->string runtime-files) "\n")
                   "\n"))
  (define c (compile-rt-source source 'scheme-runtime-rt-stress #:image-init? #f))
  (check-equal? (entry-function-label (compilation-entry-function c))
                '(rstress main))
  (compilation-image c))

(define (run-qemu image)
  (define path
    (build-path (find-system-path 'temp-dir) "rt-compiler-scheme-rt-stress.bin"))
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
                (>= n 120))
      (sleep 0.05)
      (loop (add1 n))))
  (when (eq? 'running (subprocess-status proc))
    (subprocess-kill proc #t))
  (subprocess-wait proc)
  (sync/timeout 5 (semaphore-peek-evt done))
  (sync/timeout 5 (semaphore-peek-evt edone))
  (string-append (unbox out-box) (unbox err-box)))

(define output (run-qemu (compile-runtime-image)))
(check-false (regexp-match? #rx"!" output) (format "failed assertion output: ~a" output))
(check-false (regexp-match? #rx"TRAP" output) (format "runtime trap output: ~a" output))
(check-regexp-match #rx"SOK" output)

(printf "tests/scheme/runtime-rt-stress-qemu: ok\n")
