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
     (define (plus1 (s64 x)) s64 (return (+ x 1)))
     (boundary-export plus1 (fixnum) fixnum (leaf))
     (provide plus1))
   (module app scheme
     (require rt-helper)
     (define (main) (plus1 41)))")

(define c
  (compile-scheme-source src 'app #:expected (scheme-tag-fixnum 42)))

(define img (scheme-compilation-image c))
(check-not-false (assoc '(rt-helper plus1) (image-symbols img)))
(check-equal? (scheme-compilation-entry c) '(app main))
(check-regexp-match #rx"AOK" (run-qemu img "source"))

;; ---------------------------------------------------------------------------
;; normalized source-level boundary: rt declares `boundary-export`, scheme
;; requires the module and calls the imported function directly.  No `%rt-call`,
;; no driver `#:boundaries`, and the rt function omits the hidden boundary-state
;; formal in source; the compiler synthesizes it (and binds `bstate` in may-gc
;; bodies).

(define normalized-src
  "(module rt-helper rt
     (require scheme.abi)
     (define (plus1 (s64 x)) s64 (return (+ x 1)))
     (define (check-state (s64 x)) s64
       (let (((b64 lm) (load b64 bstate (bs-live-map))))
         (return x)))
     (boundary-export plus1 (fixnum) fixnum (leaf))
     (boundary-export check-state (fixnum) fixnum (may-gc?))
     (provide plus1 check-state))
   (module app scheme
     (require rt-helper)
     (define (main) (check-state (plus1 41))))")

(define nc
  (compile-scheme-source normalized-src 'app
                         #:expected (scheme-tag-fixnum 42)))
(define nimg (scheme-compilation-image nc))
(check-not-false (assoc '(rt-helper plus1) (image-symbols nimg)))
(check-not-false (assoc '(rt-helper check-state) (image-symbols nimg)))
(check-regexp-match #rx"AOK" (run-qemu nimg "normalized"))

;; bad boundary-export declarations are compile-time diagnostics.
(check-exn
 #rx"unknown boundary parameter kind"
 (lambda ()
   (compile-scheme-source
    "(module rt-helper rt
       (define (plus1 (s64 x)) s64 (return x))
       (boundary-export plus1 (bogus) fixnum (leaf))
       (provide plus1))
     (module app scheme
       (require rt-helper)
       (define (main) (plus1 1)))"
    'app)))
(check-exn
 #rx"boundary-export target is not a local function"
 (lambda ()
   (compile-scheme-source
    "(module rt-helper rt
       (define (plus1 (s64 x)) s64 (return x))
       (boundary-export missing (fixnum) fixnum (leaf))
       (provide plus1))
     (module app scheme
       (require rt-helper)
       (define (main) (plus1 1)))"
    'app)))

;; ---------------------------------------------------------------------------
;; file-level: language comes from the module header, not the file extension.
;; Both `rt`/`scheme` shorthand and full `(module <path> <lang> ...)` forms work.

(define dir (make-temporary-file "lang-cross-file-~a" 'directory))

;; (1) shorthand files with non-standard extension: `rt` and `scheme` headers
;; select the language policy (including default syntax injection).
(define helper-path (build-path dir "helper.src"))
(define app-path (build-path dir "app.src"))

(call-with-output-file helper-path #:exists 'replace
  (lambda (out)
    (display
     "rt\n(define (plus1 (s64 x)) s64 (return (+ x 1)))\n(boundary-export plus1 (fixnum) fixnum (leaf))\n(provide plus1)\n"
     out)))

(call-with-output-file app-path #:exists 'replace
  (lambda (out)
    (display
     "scheme\n(require \"helper.src\")\n(define (main) (plus1 41))\n"
     out)))

(define fc
  (compile-scheme-file app-path #:expected (scheme-tag-fixnum 42)))
(check-regexp-match #rx"AOK" (run-qemu (scheme-compilation-image fc) "file-short"))

;; (2) full module forms with absolute file-path module paths and non-standard
;; extension; header language detection still selects rt/scheme correctly.
(define helper2-path (build-path dir "helper2.src"))
(define app2-path (build-path dir "app2.src"))
(define helper2-mp (file-path->module-path
                    (simplify-path (path->complete-path helper2-path) #f)))
(define app2-mp (file-path->module-path
                 (simplify-path (path->complete-path app2-path) #f)))
(call-with-output-file helper2-path #:exists 'replace
  (lambda (out)
    (display
     (format "(module ~a rt\n  (define (plus1 (s64 x)) s64 (return (+ x 1)))\n  (boundary-export plus1 (fixnum) fixnum (leaf))\n  (provide plus1))\n"
             helper2-mp)
     out)))
(call-with-output-file app2-path #:exists 'replace
  (lambda (out)
    (display
     (format "(module ~a scheme\n  (require \"helper2.src\")\n  (define (main) (plus1 41)))\n"
             app2-mp)
     out)))
(define fc2
  (compile-scheme-file app2-path #:expected (scheme-tag-fixnum 42)))
(check-regexp-match #rx"AOK" (run-qemu (scheme-compilation-image fc2) "file-full"))

(printf "tests/frontend/cross-language: ok\n")
