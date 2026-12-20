#lang racket/base

;; Boundary-state GC relocation test:
;;   - boundary-state stays in the movable scheme caller frame;
;;   - its current address is tracked in per-process world-context
;;     `wc-boundary-state`;
;;   - an rt may-gc? helper triggers two consecutive scheme stack flips inside
;;     one boundary call and verifies that the ctx handle is relocated each time
;;     and that the moved boundary-state fields match world-context.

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
  "(module rt.flip rt
     (require scheme.gc scheme.state.abi)
     (provide flip2)
     (define (flip2 (b64 x) (b64 ctx)) b64
       (let (((b64 b0) (load b64 ctx (wc-boundary-state))))
         (gc-collect-boundary ctx)
         (let (((b64 b1) (load b64 ctx (wc-boundary-state))))
           (let (((bool ok1)
                  (land (!= b0 0)
                        (land (!= b1 b0)
                              (land (= (load b64 b1 (bs-scheme-seg))
                                       (load b64 ctx (wc-scheme-seg)))
                                    (land (= (load b64 b1 (bs-scheme-slim))
                                             (load b64 ctx (wc-scheme-slim)))
                                          (= (load b64 b1 (bs-scheme-sfp))
                                             (load b64 ctx (wc-scheme-sfp)))))))))
             (gc-collect-boundary ctx)
             (let (((b64 b2) (load b64 ctx (wc-boundary-state))))
               (let (((bool ok2)
                      (land (= b2 b0)
                            (land (= (load b64 b2 (bs-scheme-seg))
                                     (load b64 ctx (wc-scheme-seg)))
                                  (land (= (load b64 b2 (bs-scheme-slim))
                                           (load b64 ctx (wc-scheme-slim)))
                                        (= (load b64 b2 (bs-scheme-sfp))
                                           (load b64 ctx (wc-scheme-sfp))))))))
                 (if (land ok1 ok2) (return x) (return 0)))))))))
   (module m scheme
     (require rt.flip)
     (define (main) (flip2 42))
     (provide main))")

(define manifest
  (make-scheme-boundary-manifest
   (list (make-boundary-entry '(rt.flip flip2) '(fixnum) 'fixnum 1 '(may-gc?)))))

(define c (compile-scheme-source source 'm
                                 #:rt-manifests (hash 'rt.flip manifest)
                                 #:expected (scheme-tag-fixnum 42)))
(check-equal? (scheme-compilation-entry c) '(m main))
(check-equal? (verify-core (scheme-compilation-core-module c)) '())

(define (run-qemu image)
  (define path
    (build-path (find-system-path 'temp-dir) "lang-scheme-boundary-reloc.bin"))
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
                (>= n 120))
      (sleep 0.05)
      (loop (add1 n))))
  (when (eq? 'running (subprocess-status proc))
    (subprocess-kill proc #t))
  (subprocess-wait proc)
  (sync/timeout 5 (semaphore-peek-evt done))
  (unbox out-box))

(check-regexp-match #rx"AOK" (run-qemu (scheme-compilation-image c)))

(printf "tests/driver/boundary-reloc: ok\n")
