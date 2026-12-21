#lang racket/base

;; rt syntax smoke tests: full compile positive cases and negative diagnostics.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         (prefix-in ca: "../../core/artifact.rkt")
         "../../driver/driver.rkt"
         "../../driver/api.rkt")

(define positive-sources
  (list
   (cons "control"
         #<<EOF
(module m rt
  (layout-struct Uart (size 4) (align 4) ((thr b8 0)))
  (define (put (s64 v)) void
    (set! (field-ref (deref #x10000000 Uart) thr) (truncate b8 v))
    (return))
  (define (choose (bool b)) s64 (if b (return 77) (return 78)))
  (define (main) void
    (let (((s64 i) 0))
      (while (< i 2)
        (set! i (+ i 1)))
      (when #t (put (choose #t)))
      (unless #f (put (cond [(< i 3) 65] [else 66])))
      (return)))
  (provide main))
EOF
         )
   (cons "struct"
         #<<EOF
(module m rt
  (struct Point ((x s64) (y s64)))
  (define (bump (Point p)) Point
    (set! (field-ref p x) (+ (field-ref p x) 1))
    (return p))
  (define (main) s64
    (let (((Point p) (make Point (x 3) (y 4)))
          ((Point q) (bump p)))
      (return (field-ref q x))))
  (provide main))
EOF
         )
   (cons "asm"
         #<<EOF
(module m rt
  (define (main) s64
    (let (((s64 x) 0))
      (asm (bind ((out x t)))
           (effects)
           (li t 65))
      (return x)))
  (provide main))
EOF
         )
   (cons "cond"
         #<<EOF
(module m rt
  (define (main) s64
    (let (((bool b) #f))
      (return (cond [b 1] [else 2]))))
  (provide main))
EOF
         )
   (cons "modules"
         #<<EOF
(module app rt
  (require (only-in lib inc))
  (define (main) s64 (return (inc 1)))
  (provide main))
(module lib rt
  (define (inc (s64 x)) s64 (return (+ x 1)))
  (provide inc))
EOF
         )))

(for ([entry (in-list positive-sources)])
  (define name (car entry))
  (define session (compile-rt-source (cdr entry) (string->symbol (format "~a.rt" name))))
  (define image (compilation-image session))
  (check-true (ca:image? image) name)
  (check-true (> (bytes-length (ca:image-bytes image)) 0) name))

(define (check-negative src rx label)
  (check-exn rx (lambda () (compile-rt-source src 'negative.rt)) label))

(check-negative
 "(module m rt (define (main) void '() (return)))"
 #rx"quote/quasiquote"
 "quote")

(check-negative
 "(module m rt (define (main) void (if 1 (return) (return))))"
 #rx"expected bool"
 "if-test")

(check-negative
 "(module m rt (define (main) s64 (return missing)) (provide main))"
 #rx"unbound variable: missing"
 "unbound")

(check-negative
 #<<EOF
(module m rt
  (layout-struct Bad (size 8) (align 4) ((a s64 0) (b s64 0)))
  (define (main) void (return)))
EOF
 #rx"overlap"
 "layout-overlap")

(printf "tests/syntax/rt-syntax: ok\n")
