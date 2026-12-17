#lang racket/base

;; Cross-language frontend dependency: scheme module requires rt module, rt
;; module compiles into the rt world, scheme calls it through boundary-call,
;; and the combined image runs under QEMU.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/list
         racket/path
         racket/port
         racket/runtime-path
         "../../common/api.rkt"
         "../../core/api.rkt"
         "../../lang/scheme/api.rkt"
         "../../scheme-driver.rkt")

(define (run-qemu image tag)
  (define path
    (build-path (find-system-path 'temp-dir)
                (format "lang-cross-~a.bin" tag)))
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
    (unless (or (regexp-match? #rx"OK" o)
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
;; source-level: scheme app requires rt-helper module

(define src
  "(module rt-helper rt
     (define (plus1 (b64 x) (b64 bstate)) b64 (return (+ x 1)))
     (provide plus1))
   (module app scheme
     (require rt-helper)
     (define (main) (%rt-call rt-helper/plus1 41)))")

(define c
  (compile-scheme-source
   src 'app
   #:boundaries
   (list (make-boundary-entry 'rt-helper/plus1 '(fixnum) 'fixnum '(leaf)))
   #:expected (scheme-tag-fixnum 42)))

(define img (scheme-compilation-image c))
(check-not-false (assoc '(rt-helper plus1) (image-symbols img)))
(check-equal? (scheme-compilation-entry c) '(app main))
(check-regexp-match #rx"AOK" (run-qemu img "source"))

;; ---------------------------------------------------------------------------
;; file-level: language comes from the module header, not the file extension.
;; Both `rt`/`scheme` shorthand and full `(module <path> <lang> ...)` forms work.

(define dir (make-temporary-file "lang-cross-file-~a" 'directory))

;; (1) shorthand files with non-standard extension: `rt` and `scheme` headers
;; select the language policy (including default syntax injection).
(define helper-path (build-path dir "helper.src"))
(define app-path (build-path dir "app.src"))
(define helper-mp (file-path->module-path
                   (simplify-path (path->complete-path helper-path) #f)))

(call-with-output-file helper-path #:exists 'replace
  (lambda (out)
    (display
     "rt\n(define (plus1 (b64 x) (b64 bstate)) b64 (return (+ x 1)))\n(provide plus1)\n"
     out)))

(define entry-name
  (boundary-label->entry-name (append helper-mp (list 'plus1))))
(call-with-output-file app-path #:exists 'replace
  (lambda (out)
    (display
     (format "scheme\n(require \"helper.src\")\n(define (main) (%rt-call ~a 41))\n"
             entry-name)
     out)))

(define fc
  (compile-scheme-file
   app-path
   #:boundaries
   (list (make-boundary-entry entry-name '(fixnum) 'fixnum '(leaf)))
   #:expected (scheme-tag-fixnum 42)))
(check-regexp-match #rx"AOK" (run-qemu (scheme-compilation-image fc) "file-short"))

;; (2) full module forms with absolute file-path module paths and non-standard
;; extension; header language detection still selects rt/scheme correctly.
(define helper2-path (build-path dir "helper2.src"))
(define app2-path (build-path dir "app2.src"))
(define helper2-mp (file-path->module-path
                    (simplify-path (path->complete-path helper2-path) #f)))
(define app2-mp (file-path->module-path
                 (simplify-path (path->complete-path app2-path) #f)))
(define entry-name2
  (boundary-label->entry-name (append helper2-mp (list 'plus1))))
(call-with-output-file helper2-path #:exists 'replace
  (lambda (out)
    (display
     (format "(module ~a rt\n  (define (plus1 (b64 x) (b64 bstate)) b64 (return (+ x 1)))\n  (provide plus1))\n"
             helper2-mp)
     out)))
(call-with-output-file app2-path #:exists 'replace
  (lambda (out)
    (display
     (format "(module ~a scheme\n  (require \"helper2.src\")\n  (define (main) (%rt-call ~a 41)))\n"
             app2-mp entry-name2)
     out)))
(define fc2
  (compile-scheme-file
   app2-path
   #:boundaries
   (list (make-boundary-entry entry-name2 '(fixnum) 'fixnum '(leaf)))
   #:expected (scheme-tag-fixnum 42)))
(check-regexp-match #rx"AOK" (run-qemu (scheme-compilation-image fc2) "file-full"))

(printf "tests/frontend/cross-language: ok\n")
