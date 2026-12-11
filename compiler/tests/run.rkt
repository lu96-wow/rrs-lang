#lang racket/base

(require rackunit
         racket/path
         racket/list
         racket/system)

(define here (path-only (path->complete-path (find-system-path 'run-file))))
(define tests
  (list "generic-expand-test.rkt"
        "expand-program-test.rkt"
        "rt-declare-test.rkt"
        "rt-scope-test.rkt"
        "rt-parse-test.rkt"
        "rt-typecheck-test.rkt"
        "rt-forms-test.rkt"
        "analyze-program-test.rkt"
        "rt-lower-test.rkt"
        "rt-vasm-test.rkt"
        "rt-asm-ext-test.rkt"
        "image-test.rkt"
        "program-test.rkt"))

(for ([t (in-list tests)])
  (define p (build-path here t))
  (printf "== ~a ==\n" t)
  (flush-output)
  (define ok? (system* (find-executable-path "racket") (path->string p)))
  (unless ok? (error 'next-tests "failed: ~a" t)))
