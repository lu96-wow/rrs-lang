#lang racket/base

;; Shared QEMU smoke helper for rebuild syntax/runtime tests.
;;
;; The image is written to a per-process temporary file, run with a finite
;; polling window, and killed after the completion marker appears.  stdout is
;; returned separately from stderr so exact syntax-output comparisons are
;; stable.

(provide run-qemu-image
         normalize-qemu-output)

(require racket/file
         racket/path
         racket/string
         racket/system
         "../../rt/compiler/core/api.rkt")

(define (normalize-qemu-output s)
  (string-replace s "\r\n" "\n"))

(define (run-qemu-image image
                        #:tag [tag "syntax"]
                        #:stop-pattern [stop-pattern #rx"OK|TRAP|STACK OVERFLOW"]
                        #:timeout [timeout-seconds 10])
  (define qemu-exe
    (or (find-executable-path "qemu-system-riscv64")
        (error 'qemu "qemu-system-riscv64 not found")))
  (define path
    (build-path (find-system-path 'temp-dir)
                (format "lang-rebuild-~a-~a-~a.bin"
                        tag (current-milliseconds) (random 1000000))))
  (call-with-output-file path
    #:exists 'replace
    (lambda (out) (write-bytes (image->bytes image) out)))
  (dynamic-wind
    void
    (lambda ()
      (define-values (proc stdout stdin stderr)
        (parameterize ([subprocess-group-enabled #t])
          (subprocess #f #f #f qemu-exe
                      "-machine" "virt"
                      "-nographic"
                      "-bios" "none"
                      "-kernel" (path->string path))))
      (close-output-port stdin)
      (define out-acc (box ""))
      (define err-acc (box ""))
      (define done-out (make-semaphore))
      (define done-err (make-semaphore))
      (thread
       (lambda ()
         (with-handlers ([exn? (lambda (_e) (void))])
           (let loop ()
             (define c (read-char stdout))
             (unless (eof-object? c)
               (set-box! out-acc
                         (string-append (unbox out-acc) (string c)))
               (loop))))
         (semaphore-post done-out)))
      (thread
       (lambda ()
         (with-handlers ([exn? (lambda (_e) (void))])
           (let loop ()
             (define c (read-char stderr))
             (unless (eof-object? c)
               (set-box! err-acc
                         (string-append (unbox err-acc) (string c)))
               (loop))))
         (semaphore-post done-err)))
      (let loop ([steps 0])
        (define o (unbox out-acc))
        (unless (or (regexp-match? stop-pattern o)
                    (>= (* steps 50) (* timeout-seconds 1000)))
          (sleep 0.05)
          (loop (add1 steps))))
      (when (eq? 'running (subprocess-status proc))
        (subprocess-kill proc #t))
      (subprocess-wait proc)
      (sync/timeout 5 (semaphore-peek-evt done-out))
      (sync/timeout 5 (semaphore-peek-evt done-err))
      (values (normalize-qemu-output (unbox out-acc))
              (normalize-qemu-output (unbox err-acc))))
    (lambda ()
      (when (file-exists? path) (delete-file path)))))
