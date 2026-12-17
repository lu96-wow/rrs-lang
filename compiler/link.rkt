#lang racket/base

;; Standalone world-artifact linker CLI.
;;
;;   racket compiler/link.rkt [FILE.world ...] -o OUT.bin
;;                             [--base N] [--entry-label SYM]
;;
;; Reads independently compiled rt/scheme `world-artifact` files (written by
;; `scheme-main.rkt --emit-worlds DIR` or `write-world-artifact-file`), validates
;; them, combines their named sections with `link-world-artifacts`, and writes
;; the final flat image.

(provide main
         link-world-files)

(require racket/list
         racket/path
         racket/port
         racket/string
         "common/diagnostic.rkt"
         "common/error.rkt"
         "core/api.rkt")

(define (usage)
  (eprintf "usage: racket compiler/link.rkt FILE.world ... -o OUT.bin\n")
  (eprintf "         [--base N] [--entry-label SYM] [--debug-errors]\n"))

(define (parse-integer s who)
  (define n (string->number s 0))
  (unless (exact-integer? n)
    (error who "expected integer, got ~a" s))
  n)

(define (parse-args args)
  (let loop ([rest args] [inputs '()] [output #f] [base #f]
             [entry-label 'scheme-boot] [debug? #f])
    (cond
      [(null? rest)
       (values (reverse inputs) output base entry-label debug?)]
      [else
       (define a (car rest))
       (define tail (cdr rest))
       (cond
         [(member a '("-h" "--help")) (usage) (exit 0)]
         [(member a '("-o" "--output"))
          (when (null? tail) (usage) (exit 2))
          (loop (cdr tail) inputs (car tail) base entry-label debug?)]
         [(equal? a "--base")
          (when (null? tail) (usage) (exit 2))
          (loop (cdr tail) inputs output
                (parse-integer (car tail) '--base) entry-label debug?)]
         [(equal? a "--entry-label")
          (when (or (null? tail) (string=? (car tail) ""))
            (usage) (exit 2))
          (loop (cdr tail) inputs output base
                (string->symbol (car tail)) debug?)]
         [(member a '("--debug-errors" "--error-debug"))
          (loop tail inputs output base entry-label #t)]
         [(and (string-prefix? a "-") (not (equal? a "-")))
          (usage) (exit 2)]
         [else
          (loop tail (cons a inputs) output base entry-label debug?)])])))

(define (link-world-files input-paths
                          #:base [base default-image-base]
                          #:entry-label [entry-label 'scheme-boot])
  (unless (pair? input-paths)
    (raise-arguments-error 'linker "no world artifact input files"))
  (define artifacts (map read-world-artifact-file input-paths))
  (link-world-artifacts artifacts #:base base #:entry-label entry-label))

(define (main argv)
  (define args (vector->list argv))
  (with-handlers ([exn:fail?
                   (lambda (e)
                     (eprintf "~a\n" (diagnostics->string (exn->diagnostics e)))
                     (exit 1))])
    (define-values (inputs output base entry-label debug?)
      (parse-args args))
    (when (null? inputs)
      (usage)
      (exit 2))
    (define out-path
      (or output
          (if (= 1 (length inputs))
              (path-replace-extension (string->path (car inputs))
                                      (string->path ".bin"))
              (string->path "a.bin"))))
    (parameterize ([current-diagnostic-detail (if debug? 'debug 'default)])
      (with-handlers ([exn:fail?
                       (lambda (e)
                         (eprintf "~a\n" (diagnostics->string (exn->diagnostics e)))
                         (exit 1))])
        (define img
          (link-world-files inputs
                            #:base (or base default-image-base)
                            #:entry-label entry-label))
        (call-with-output-file out-path #:exists 'replace
          (lambda (out) (write-bytes (image->bytes img) out)))
        (define segs (image-segments img))
        (printf "linked ~a -> ~a (~a bytes, ~a sections)\n"
                (string-join inputs " ")
                out-path
                (bytes-length (image->bytes img))
                (length segs))))
    0))

(module+ main
  (exit (main (current-command-line-arguments))))
