#lang racket/base

;; Single rt compiler CLI entry:
;;
;;   racket rebuild/driver/main.rkt FILE.rt [-o OUT.bin] [--base N]
;;        [--no-image-init] [--print-layer L]
;;        [--print <entity-kind>:<entity-id>[:<facet>][@<view>]]
;;        [--print-store <facet-pattern>] [--core | --asm]
;;
;; Diagnostics are raised only at this boundary and rendered using the shared
;; diagnostic text renderer.

(provide main)

(require racket/list
         racket/path
         racket/port
         racket/string
         (prefix-in ci: "../core/info/api.rkt")
         (prefix-in ca: "../core/artifact.rkt")
         "driver.rkt"
         "api.rkt"
         "print.rkt"
         "session.rkt")

(define (usage [out (current-output-port)])
  (fprintf out "usage: racket rebuild/driver/main.rkt FILE.rt [-o OUT.bin]\n")
  (fprintf out "         [--base N] [--no-image-init] [--print-layer L]\n")
  (fprintf out "         [--print <entity-kind>:<entity-id>[:facet][@view]]\n")
  (fprintf out "         [--print-store <facet-pattern>] [--core | --asm]\n"))

(define (parse-integer s who)
  (define n (string->number s))
  (unless (exact-integer? n)
    (error who "expected integer, got ~a" s))
  n)

(struct cli-options
  (input output base image-init? layers prints stores mode)
  #:transparent)

(define (parse-args args)
  (let loop ([rest args]
             [input #f] [output #f] [base #f] [image-init? #t]
             [layers '()] [prints '()] [stores '()]
             [mode 'image])
    (cond
      [(null? rest)
       (cli-options input output base image-init?
                    (reverse layers) (reverse prints) (reverse stores)
                    mode)]
      [else
       (define a (car rest))
       (define tail (cdr rest))
       (cond
         [(member a '("-h" "--help"))
          (usage)
          (exit 0)]
         [(member a '("-o" "--output"))
          (when (null? tail) (usage (current-error-port)) (exit 2))
          (loop (cdr tail) input (car tail) base image-init?
                layers prints stores mode)]
         [(equal? a "--base")
          (when (null? tail) (usage (current-error-port)) (exit 2))
          (loop (cdr tail) input output
                (parse-integer (car tail) '--base)
                image-init? layers prints stores mode)]
         [(equal? a "--no-image-init")
          (loop tail input output base #f layers prints stores mode)]
         [(equal? a "--print-layer")
          (when (null? tail) (usage (current-error-port)) (exit 2))
          (loop (cdr tail) input output base image-init?
                (cons (car tail) layers) prints stores mode)]
         [(equal? a "--print")
          (when (null? tail) (usage (current-error-port)) (exit 2))
          (loop (cdr tail) input output base image-init?
                layers (cons (car tail) prints) stores mode)]
         [(equal? a "--print-store")
          (when (null? tail) (usage (current-error-port)) (exit 2))
          (loop (cdr tail) input output base image-init?
                layers prints (cons (car tail) stores) mode)]
         [(equal? a "--core")
          (loop tail input output base image-init?
                layers prints stores 'core)]
         [(equal? a "--asm")
          (loop tail input output base image-init?
                layers prints stores 'asm)]
         [(member a '("--debug-errors" "--error-debug"))
          (loop tail input output base image-init?
                layers prints stores mode)]
         [(and (string-prefix? a "-") (not (equal? a "-")))
          (usage (current-error-port))
          (exit 2)]
         [input
          (usage (current-error-port))
          (exit 2)]
         [else
          (loop tail a output base image-init?
                layers prints stores mode)])])))

(define (output-path-for opts)
  (or (cli-options-output opts)
      (cond
        [(equal? (cli-options-input opts) "-")
         (string->path "a.bin")]
        [else
         (default-output-path (string->path (cli-options-input opts)))])))

(define (main argv)
  (define args (vector->list argv))
  (with-handlers
      ([exn:fail?
        (lambda (e)
          (eprintf "~a\n" (exn-message e))
          (exit 1))])
    (define opts (parse-args args))
    (define input (cli-options-input opts))
    (unless input
      (usage (current-error-port))
      (exit 2))
    (define stdin? (equal? input "-"))
    (define base (or (cli-options-base opts) default-image-base))
    (define image-init? (cli-options-image-init? opts))
    (define session
      (if stdin?
          (compile-rt-source (port->string (current-input-port))
                             '<stdin>
                             #:base base
                             #:image-init? image-init?)
          (compile-rt-file input
                           #:base base
                           #:image-init? image-init?)))
    (define store (session-store session))
    ;; requested prints
    (for ([layer (in-list (cli-options-layers opts))])
      (print-layer session (string->symbol layer)))
    (for ([spec (in-list (cli-options-prints opts))])
      (print-print-spec session spec))
    (for ([pattern (in-list (cli-options-stores opts))])
      (print-store session pattern))
    ;; alternative modes
    (case (cli-options-mode opts)
      [(core)
       (define pid (program-id-of-session session))
       (if (and pid (ci:store-has? store pid 'program/core-index))
           (print-session-facet session pid 'program/core-index 'sexp)
           (error 'main "--core: no program/core-index in session"))]
      [(asm)
       (define pid (program-id-of-session session))
       (if (and pid (ci:store-has? store pid 'program/asm))
           (print-session-facet session pid 'program/asm 'sexp)
           (error 'main "--asm: no program/asm in session"))]
      [else
       (define print-only?
         (and (null? (cli-options-layers opts))
              (null? (cli-options-prints opts))
              (null? (cli-options-stores opts))))
       (when (or (cli-options-output opts) print-only?)
         (define out-path (output-path-for opts))
         (define img (compilation-image session))
         (unless (ca:image? img)
           (error 'main "no image facet in session"))
         (write-image! img out-path)
         (printf "compiled ~a -> ~a (~a bytes)\n"
                 (if stdin? "<stdin>" input)
                 out-path
                 (bytes-length (ca:image-bytes img))))])
    0))

(module+ main
  (exit (main (current-command-line-arguments))))
