#lang racket/base

(require racket/list
         racket/system
         racket/runtime-path)

(define-runtime-path here ".")

(define tests
  '("frontend-test.rkt"))

(for ([t (in-list tests)])
  (define path (build-path here t))
  (printf "== ~a\n" t)
  (define ok? (system* (find-executable-path "racket") path))
  (unless ok?
    (error 'run "test failed: ~a" t)))

(printf "all compiler-rebuild tests passed\n")
