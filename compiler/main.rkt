#lang racket/base

;; Single rt compiler CLI entry:
;;
;;   racket compiler/main.rkt FILE.rt [-o OUT.bin]
;;                              [--base N] [--no-image-init]
;;                              [--core | --asm]
;;
;; `racket compiler FILE.rt` does not work because Racket does not run a
;; directory; use this file (or a shell script that calls it).

(provide main)

(require racket/list
         racket/path
         racket/port
         racket/string
         "common/diagnostic.rkt"
         "common/error.rkt"
         "driver.rkt"
         "core/api.rkt")

(define (usage)
  (eprintf "usage: racket compiler/main.rkt FILE.rt [-o OUT.bin]\n")
  (eprintf "         [--base N] [--no-image-init] [--core | --asm]\n"))

(define (parse-integer s who)
  (define n (string->number s 0))
  (unless (exact-integer? n)
    (error who "expected integer, got ~a" s))
  n)

(define (parse-args args)
  (let loop ([rest args] [input #f] [output #f] [base #f]
             [image-init? #t] [mode 'image])
    (cond
      [(null? rest)
       (values input output base image-init? mode)]
      [else
       (define a (car rest))
       (define tail (cdr rest))
       (cond
         [(member a '("-h" "--help"))
          (usage)
          (exit 0)]
         [(member a '("-o" "--output"))
          (when (null? tail) (usage) (exit 2))
          (loop (cdr tail) input (car tail) base image-init? mode)]
         [(equal? a "--base")
          (when (null? tail) (usage) (exit 2))
          (loop (cdr tail) input output
                (parse-integer (car tail) '--base)
                image-init? mode)]
         [(equal? a "--no-image-init")
          (loop tail input output base #f mode)]
         [(equal? a "--core")
          (loop tail input output base image-init? 'core)]
         [(equal? a "--asm")
          (loop tail input output base image-init? 'asm)]
         [(and (string-prefix? a "-") (not (equal? a "-")))
          (usage)
          (exit 2)]
         [input
          (usage)
          (exit 2)]
         [else
          (loop tail a output base image-init? mode)])])))

(define (report-error e)
  (eprintf "error: ~a\n" (exn-message e)))

(define (main argv)
  (define args (vector->list argv))
  (define-values (input output base image-init? mode)
    (parse-args args))
  (unless input
    (usage)
    (exit 2))
  (with-handlers ([exn:fail?
                   (lambda (e)
                     (report-error e)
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
               (bytes-length (image->bytes img)))]))
  0)

(module+ main
  (exit (main (current-command-line-arguments))))
