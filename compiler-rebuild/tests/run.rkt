#lang racket/base

(require racket/list
         racket/system
         racket/runtime-path)

(define-runtime-path here ".")

(define tests
  '("frontend-test.rkt"
    "../spec/macro/golden.rkt"
    "../spec/graph/golden.rkt"
    "../spec/binding/golden.rkt"
    "../spec/phase/golden.rkt"
    "../spec/head/golden.rkt"
    "../spec/head/policy-golden.rkt"
    "../spec/reader/golden.rkt"))

(for ([t (in-list tests)])
  (define path (build-path here t))
  (printf "== ~a\n" t)
  (define ok? (system* (find-executable-path "racket") path))
  (unless ok?
    (error 'run "test failed: ~a" t)))

(printf "all compiler-rebuild tests passed\n")
