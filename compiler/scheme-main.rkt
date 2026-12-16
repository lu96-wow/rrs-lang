#lang racket/base

;; Scheme compiler CLI: FILE.scm -> flat image.

(provide main)

(require racket/list
         racket/path
         racket/port
         racket/string
         "common/diagnostic.rkt"
         "common/error.rkt"
         "core/api.rkt"
         "scheme-driver.rkt")

(define (usage)
  (eprintf "usage: racket compiler/scheme-main.rkt FILE.scm [-o OUT.bin]\n")
  (eprintf "         [--base N] [--expected N] [--core | --asm]\n"))

(define (parse-integer s who)
  (define n (string->number s))
  (unless (exact-integer? n)
    (error who "expected integer, got ~a" s))
  n)

(define (parse-args args)
  (let loop ([rest args] [input #f] [output #f] [base #f]
             [expected #f] [mode 'image])
    (cond
      [(null? rest)
       (values input output base expected mode)]
      [else
       (define a (car rest))
       (define tail (cdr rest))
       (cond
         [(member a '("-h" "--help")) (usage) (exit 0)]
         [(member a '("-o" "--output"))
          (when (null? tail) (usage) (exit 2))
          (loop (cdr tail) input (car tail) base expected mode)]
         [(equal? a "--base")
          (when (null? tail) (usage) (exit 2))
          (loop (cdr tail) input output
                (parse-integer (car tail) '--base) expected mode)]
         [(equal? a "--expected")
          (when (null? tail) (usage) (exit 2))
          (loop (cdr tail) input output base
                (parse-integer (car tail) '--expected) mode)]
         [(equal? a "--core") (loop tail input output base expected 'core)]
         [(equal? a "--asm") (loop tail input output base expected 'asm)]
         [(and (string-prefix? a "-") (not (equal? a "-")))
          (usage) (exit 2)]
         [input (usage) (exit 2)]
         [else (loop tail a output base expected mode)])])))

(define (main argv)
  (with-handlers ([exn:fail?
                   (lambda (e)
                     (eprintf "~a\n"
                              (diagnostics->string (exn->diagnostics e)))
                     (exit 1))])
    (define-values (input output base expected mode)
      (parse-args (vector->list argv)))
    (unless input (usage) (exit 2))
    (define c
      (if (equal? input "-")
          (compile-scheme-source (port->string (current-input-port))
                                 '<stdin>
                                 #:base (or base default-image-base)
                                 #:expected expected)
          (compile-scheme-file input
                               #:base (or base default-image-base)
                               #:expected expected)))
    (case mode
      [(core) (write (scheme-compilation-core-module c)) (newline)]
      [(asm) (write (asm->datum (scheme-compilation-asm c))) (newline)]
      [else
       (define out
         (or output
             (if (equal? input "-")
                 (string->path "a.bin")
                 (path-replace-extension input (string->path ".bin")))))
       (define img (scheme-compilation-image c))
       (write-scheme-image! img out)
       (printf "compiled ~a -> ~a (~a bytes)\n"
               input out (bytes-length (image->bytes img)))]))
  0)

(module+ main
  (exit (main (current-command-line-arguments))))
