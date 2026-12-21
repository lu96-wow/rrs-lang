#lang racket/base

;; CLI tests for rebuild/driver/main.rkt.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/list
         racket/path
         racket/port
         racket/string
         racket/runtime-path)

(define-runtime-path here ".")
(define repo-root (simplify-path (build-path here ".." "..") #f))
(define main-path (build-path repo-root "driver" "main.rkt"))
(define app-path
  (simplify-path (build-path here ".." "fixtures" "driver" "app.rt") #f))
(define racket-exe (find-executable-path "racket"))

(define (run-cli args)
  (define-values (proc stdout stdin stderr)
    (apply subprocess #f #f #f racket-exe
           (path->string main-path) args))
  (close-output-port stdin)
  (define out-box (box ""))
  (define err-box (box ""))
  (define t-out (thread (lambda () (set-box! out-box (port->string stdout)))))
  (define t-err (thread (lambda () (set-box! err-box (port->string stderr)))))
  (subprocess-wait proc)
  (thread-wait t-out)
  (thread-wait t-err)
  (values (subprocess-status proc) (unbox out-box) (unbox err-box)))

(define tmp (make-temporary-file "rt-cli-test-~a" 'directory))
(define out-bin (build-path tmp "out.bin"))

(define-values (code out err)
  (run-cli (list (path->string app-path)
                 "-o" (path->string out-bin)
                 "--print-layer" "world"
                 "--print" "image:rt:image@summary"
                 "--print-store" "world/*")))
(check-equal? code 0 err)
(check-true (file-exists? out-bin))
(check-true (> (file-size out-bin) 0))
(check-true (string-contains? out "world/artifact"))
(check-true (string-contains? out "view summary image"))
(check-true (string-contains? out "world/sections"))
(check-true (string-contains? out "compiled "))

(define-values (core-code core-out core-err)
  (run-cli (list (path->string app-path) "--core")))
(check-equal? core-code 0 core-err)
(check-true (string-contains? core-out "program/core-index"))

(define-values (asm-code asm-out asm-err)
  (run-cli (list (path->string app-path) "--asm")))
(check-equal? asm-code 0 asm-err)
(check-true (string-contains? asm-out "program/asm"))

(define-values (noinit-code noinit-out noinit-err)
  (run-cli (list (path->string app-path)
                 "--no-image-init"
                 "-o" (path->string (build-path tmp "noinit.bin")))))
(check-equal? noinit-code 0 noinit-err)
(check-true (string-contains? noinit-out "compiled "))

(define-values (bad-code bad-out bad-err)
  (run-cli (list (path->string app-path) "--print" "image:rt:no/such@sexp")))
(check-not-equal? bad-code 0)

(delete-directory/files tmp)
(printf "tests/driver/cli: ok\n")
