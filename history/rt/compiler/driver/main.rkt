#lang racket/base

;; Single rt compiler CLI entry:
;;
;;   racket compiler/main.rkt FILE.rt [-o OUT.bin]
;;                              [--base N] [--no-image-init]
;;                              [--debug-errors]
;;                              [--core | --asm]
;;
;; `racket compiler FILE.rt` does not work because Racket does not run a
;; directory; use this file (or a shell script that calls it).
;;
;; Error output has two detail levels:
;;   default : <file>:<start>-<end>: error[<kind>]: <message>
;;   enhanced: default + compiler pipeline origin/form for debugging
;;             (enabled by --debug-errors)

(provide main)

(require racket/list
         racket/path
         racket/port
         racket/string
         "../common/diagnostic.rkt"
         "../common/error.rkt"
         "driver.rkt"
         "../backend/api.rkt")

(define (usage)
  (eprintf "usage: racket compiler/main.rkt FILE.rt [-o OUT.bin]\n")
  (eprintf "         [--base N] [--no-image-init] [--debug-errors] [--core | --asm]\n"))

(define (parse-integer s who)
  (define n (string->number s 0))
  (unless (exact-integer? n)
    (error who "expected integer, got ~a" s))
  n)

(define (parse-args args)
  (let loop ([rest args] [input #f] [output #f] [base #f]
             [image-init? #t] [debug-errors? #f] [mode 'image])
    (cond
      [(null? rest)
       (values input output base image-init? debug-errors? mode)]
      [else
       (define a (car rest))
       (define tail (cdr rest))
       (cond
         [(member a '("-h" "--help"))
          (usage)
          (exit 0)]
         [(member a '("-o" "--output"))
          (when (null? tail) (usage) (exit 2))
          (loop (cdr tail) input (car tail) base image-init? debug-errors? mode)]
         [(equal? a "--base")
          (when (null? tail) (usage) (exit 2))
          (loop (cdr tail) input output
                (parse-integer (car tail) '--base)
                image-init? debug-errors? mode)]
         [(equal? a "--no-image-init")
          (loop tail input output base #f debug-errors? mode)]
         [(member a '("--debug-errors" "--error-debug"))
          (loop tail input output base image-init? #t mode)]
         [(equal? a "--core")
          (loop tail input output base image-init? debug-errors? 'core)]
         [(equal? a "--asm")
          (loop tail input output base image-init? debug-errors? 'asm)]
         [(and (string-prefix? a "-") (not (equal? a "-")))
          (usage)
          (exit 2)]
         [input
          (usage)
          (exit 2)]
         [else
          (loop tail a output base image-init? debug-errors? mode)])])))

(define (report-error e debug-errors?)
  (define ds (exn->diagnostics e))
  (define detail (if debug-errors? 'debug 'default))
  (parameterize ([current-diagnostic-detail detail])
    (eprintf "~a\n" (diagnostics->string ds detail))))

(define (main argv)
  (define args (vector->list argv))
  (with-handlers ([exn:fail?
                   (lambda (e)
                     ;; parse-args errors do not have an explicit detail flag;
                     ;; fall back to the default (type + source) rendering.
                     (report-error e #f)
                     (exit 1))])
    (define-values (input output base image-init? debug-errors? mode)
      (parse-args args))
    (unless input
      (usage)
      (exit 2))
    (parameterize ([current-diagnostic-detail
                    (if debug-errors? 'debug 'default)])
      (with-handlers ([exn:fail?
                       (lambda (e)
                         (report-error e debug-errors?)
                         (exit 1))])
        (define stdin? (equal? input "-"))
        (define source
          (if stdin? (port->string (current-input-port)) input))
        (define c
          (if stdin?
              (compile-rt-source source '<stdin> #:image-init? image-init?)
              (compile-rt-file input
                               #:base (or base default-image-base)
                               #:image-init? image-init?)))
        (case mode
          [(core)
           (write (compilation-core-module c) (current-output-port))
           (newline)]
          [(asm)
           (write (asm->datum (compilation-asm c)) (current-output-port))
           (newline)]
          [else
           (define out-path
             (or output
                 (if stdin?
                     (string->path "a.bin")
                     (default-output-path (string->path input)))))
           (define img (compilation-image c))
           (write-image! img out-path)
           (printf "compiled ~a -> ~a (~a bytes)\n"
                   (if stdin? "<stdin>" input)
                   out-path
                   (bytes-length (image->bytes img)))])))
    0))

(module+ main
  (exit (main (current-command-line-arguments))))
