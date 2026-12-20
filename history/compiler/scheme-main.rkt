#lang racket/base

;; Scheme compiler CLI: FILE.scm -> flat image.

(provide main)

(require racket/list
         racket/file
         racket/path
         racket/port
         racket/string
         "common/diagnostic.rkt"
         "common/error.rkt"
         "core/api.rkt"
         "scheme-driver.rkt")

(define (usage)
  (eprintf "usage: racket compiler/scheme-main.rkt FILE.scm [-o OUT.bin]\n")
  (eprintf "         [--base N] [--expected N] [--core | --asm]\n")
  (eprintf "         [--emit-worlds DIR]   ; write rt.world + scheme.world\n"))

(define (parse-integer s who)
  (define n (string->number s))
  (unless (exact-integer? n)
    (error who "expected integer, got ~a" s))
  n)

(define (parse-args args)
  (let loop ([rest args] [input #f] [output #f] [base #f]
             [expected #f] [mode 'image] [emit-worlds #f])
    (cond
      [(null? rest)
       (values input output base expected mode emit-worlds)]
      [else
       (define a (car rest))
       (define tail (cdr rest))
       (cond
         [(member a '("-h" "--help")) (usage) (exit 0)]
         [(member a '("-o" "--output"))
          (when (null? tail) (usage) (exit 2))
          (loop (cdr tail) input (car tail) base expected mode emit-worlds)]
         [(equal? a "--base")
          (when (null? tail) (usage) (exit 2))
          (loop (cdr tail) input output
                (parse-integer (car tail) '--base) expected mode emit-worlds)]
         [(equal? a "--expected")
          (when (null? tail) (usage) (exit 2))
          (loop (cdr tail) input output base
                (parse-integer (car tail) '--expected) mode emit-worlds)]
         [(equal? a "--emit-worlds")
          (when (null? tail) (usage) (exit 2))
          (loop (cdr tail) input output base expected mode (car tail))]
         [(equal? a "--core") (loop tail input output base expected 'core emit-worlds)]
         [(equal? a "--asm") (loop tail input output base expected 'asm emit-worlds)]
         [(and (string-prefix? a "-") (not (equal? a "-")))
          (usage) (exit 2)]
         [input (usage) (exit 2)]
         [else (loop tail a output base expected mode emit-worlds)])])))

(define (main argv)
  (with-handlers ([exn:fail?
                   (lambda (e)
                     (eprintf "~a\n"
                              (diagnostics->string (exn->diagnostics e)))
                     (exit 1))])
    (define-values (input output base expected mode emit-worlds)
      (parse-args (vector->list argv)))
    (unless input (usage) (exit 2))
    (if emit-worlds
        (let-values ([(scheme-world rt-world)
                      (if (equal? input "-")
                          (compile-scheme-source-worlds
                           (port->string (current-input-port))
                           '<stdin>
                           #:expected expected)
                          (compile-scheme-file-worlds
                           input
                           #:expected expected))])
          (define dir (string->path emit-worlds))
          (make-directory* dir)
          (define scheme-path (build-path dir "scheme.world"))
          (define rt-path (build-path dir "rt.world"))
          (write-world-artifact-file scheme-world scheme-path)
          (write-world-artifact-file rt-world rt-path)
          (printf "emitted ~a and ~a\n" scheme-path rt-path))
        (let ([c (if (equal? input "-")
                     (compile-scheme-source
                      (port->string (current-input-port))
                      '<stdin>
                      #:base (or base default-image-base)
                      #:expected expected)
                     (compile-scheme-file
                      input
                      #:base (or base default-image-base)
                      #:expected expected))])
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
                     input out (bytes-length (image->bytes img)))])))
    0))

(module+ main
  (exit (main (current-command-line-arguments))))
