#lang racket/base
(require rackunit
         "../driver/api.rkt"
         "../core/api.rkt"
         "../common/api.rkt")

;; Compile the rt runtime base: memmove/memcmp, alloc-zero, object header.
(define pc
  (compile-program-files (list "examples/rt/runtime-base.rt")))
(define r (program-compilation-result pc))
(check-true (bytes? (image-result-image r)))
(check-true (> (bytes-length (image-result-image r)) 0))
(printf "runtime-base-test: ok, image=~a bytes\n"
        (bytes-length (image-result-image r)))
