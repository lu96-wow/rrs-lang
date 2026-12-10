#lang racket/base

;; The pipeline trunk (01 §3):
;;
;;   text --read-program--> syntax --expand-program--> syntax
;;        --parse-program--> core-expr --optimize-program--> core-expr
;;
;; Each stage is a pure function.  `compilation` only records the intermediate
;; values so the CLI, tests, and later stages can inspect the same run.

(provide
 (struct-out compilation)
 compile-source
 compile-forms
 compile-file
 read-program
 expand-program
 parse-program
 optimize-program)

(require racket/port
         "../syntax/api.rkt"
         "../syntax/api.rkt"
         "../scheme/api.rkt"
         "../scheme/api.rkt")

(struct compilation (source expanded core optimized) #:transparent)

;; ---------------------------------------------------------------------------
;; trunk

(define (compile-source text [source '<string>])
  (define forms (read-program text source))
  (compile-forms forms source))

(define (compile-forms forms [source '<forms>])
  (unless (and (pair? forms) (null? (cdr forms)))
    (error 'compile-source "expected exactly one module form, got ~a"
           (length forms)))
  (define expanded (expand-program (car forms)))
  (define core (parse-program expanded))
  (define optimized (optimize-program core))
  (compilation source expanded core optimized))

(define (compile-file path)
  (define p (if (path? path) path (string->path path)))
  (call-with-input-file p
    (lambda (in)
      (compile-source (port->string in) (path->string p)))))

;; ---------------------------------------------------------------------------
;; stages

(define (read-program text [source '<string>])
  (read-syntax-string text source))

(define (expand-program form)
  (expand-module form))

(define (parse-program expanded)
  (parse-module expanded))

(define (optimize-program core)
  (static-expand core (make-static-env core)))
