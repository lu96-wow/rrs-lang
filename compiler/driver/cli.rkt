#lang racket/base

;; Small command-line driver:
;;   racket compiler/driver/cli.rkt FILE [--expand|--core|--static] [--datum]
;;
;; Default output is the statically-folded core-expr.

(provide main)

(require racket/port
         racket/string
         "./main.rkt"
         "../syntax/api.rkt"
         "../common/api.rkt"
         "../syntax/api.rkt")

(define (usage)
  (eprintf "usage: racket compiler/driver/cli.rkt FILE [--expand|--core|--static] [--datum]\n")
  (exit 2))

(define (main argv)
  (define args (vector->list argv))
  (define stage 'static)
  (define print-datum? #f)
  (define input-path #f)
  (for ([a (in-list args)])
    (cond
      [(member a '("--expand" "--syntax")) (set! stage 'expand)]
      [(equal? a "--core") (set! stage 'core)]
      [(equal? a "--static") (set! stage 'static)]
      [(equal? a "--datum") (set! print-datum? #t)]
      [(member a '("-h" "--help")) (usage)]
      [(string-prefix? a "--") (usage)]
      [input-path (usage)]
      [else (set! input-path a)]))
  (unless input-path (usage))
  (with-handlers ([exn:fail? (lambda (e) (report-error e) (exit 1))]
                  [(lambda (v) #t) (lambda (e) (report-error e) (exit 1))])
    (define result
      (if (equal? input-path "-")
          (compile-source (port->string (current-input-port)) '<stdin>)
          (compile-file input-path)))
    (case stage
      [(expand)
       (if print-datum?
           (displayln (stx->datum (compilation-expanded result)))
           (begin
             (write (compilation-expanded result) (current-output-port))
             (newline)))]
      [(core)
       (write (compilation-core result) (current-output-port))
       (newline)]
      [(static)
       (if print-datum?
           (displayln (compilation-optimized result))
           (begin
             (write (compilation-optimized result) (current-output-port))
             (newline)))])))

(define (report-error e)
  (cond
    [(syntax-exn? e)
     (eprintf "~a: ~a at ~a\n"
              (syntax-exn-who e)
              (syntax-exn-msg e)
              (or (and (syntax-exn-srcloc e)
                       (let ([l (syntax-exn-srcloc e)])
                         (format "~a:~a-~a"
                                 (or (srcloc-source l) '?)
                                 (srcloc-start l) (srcloc-end l))))
                  "unknown location"))
     (when (syntax-exn-form e)
       (eprintf "  in: ~s\n" (stx->datum (syntax-exn-form e))))]
    [(reader-error? e)
     (eprintf "read error: ~a at ~a\n" (exn-message e) (reader-error-srcloc e))]
    [(exn:fail? e) (eprintf "error: ~a\n" (exn-message e))]
    [else (eprintf "error: ~s\n" e)]))

(module+ main
  (main (current-command-line-arguments)))
