#lang racket/base

;; Shared scheme QEMU test support.
;;
;; - one place to compile a scheme source into an image;
;; - one place to run an image through QEMU with a per-process temp file;
;; - batch independent non-trap check programs into one module image so the
;;   expensive L3 image composition/link step runs once instead of N times.

(provide compile-scheme-image
         run-qemu
         combine-check-sources
         run-batched-program-checks!)

(require racket/list
         racket/string
         rackunit
         "../../../rt/compiler/common/api.rkt"
         "../../compiler/api.rkt"
         "../../compiler/driver.rkt"
         "../../../tests/support/qemu.rkt")

(define (compile-scheme-image src expected-tagged)
  (define c (compile-scheme-source src 'm #:expected expected-tagged))
  (scheme-compilation-image c))

(define (run-qemu image #:tag [tag "scheme"])
  (define-values (out err)
    (run-qemu-image image
                    #:tag tag
                    #:stop-pattern #rx"OK|TRAP|STACK OVERFLOW"))
  (string-append out err))

(define (rename-check-module src index)
  ;; Every check source uses the same single module header.  Give it a unique
  ;; module path and export its `main` so the batch driver can call it.
  (define module-name (format "batch-check-~a" index))
  (define m
    (regexp-match-positions #rx"^\\(module[ \t\n]+m[ \t\n]+scheme" src))
  (unless m
    (error 'combine-check-sources "check source has no (module m scheme) header"))
  (define start (caar m))
  (define end (cdr (car m)))
  (string-append (substring src 0 start)
                 (format "(module ~a scheme (provide main)" module-name)
                 (substring src end)))

(define (combine-check-sources checks)
  ;; checks = ((src expected-value) ...).  Each module's `main` is imported as
  ;; `check-N`; the batch main compares every result to its expected value and
  ;; returns 42 only when all pass (0 otherwise).
  (define n (length checks))
  (define modules
    (for/list ([ck (in-list checks)] [i (in-naturals)])
      (rename-check-module (car ck) i)))
  (define requires
    (string-join
     (for/list ([i (in-range n)])
       (format "(rename-in batch-check-~a [main check-~a])" i i))
     " "))
  (define body
    (let loop ([i 0])
      (if (= i n)
          "42"
          (format "(if (= (check-~a) ~a) ~a 0)"
                  i (cadr (list-ref checks i))
                  (loop (add1 i))))))
  (string-join
   (append modules
           (list (format "(module batch-driver scheme
  (require ~a)
  (define (main) ~a))" requires body)))
   "\n"))

(define default-batch-size 8)

(define (run-batched-program-checks! checks
                                     #:tag [tag "scheme"]
                                     #:batch-size [batch-size default-batch-size])
  ;; Compile/run independent non-trap checks in modest chunks.  Correctness is
  ;; unchanged: each check still asserts its own expected value and a chunk
  ;; returns the success sentinel only when every check in that chunk matches.
  ;; Chunking bounds the generated driver's frame slot count so deep-recursion
  ;; checks keep the same stack headroom as standalone runs, and avoids making
  ;; the composed scheme-text section so large that image linking dominates.
  (for ([chunk (in-list (chunks checks batch-size))] [i (in-naturals)])
    (cond
      [(= (length chunk) 1)
       (define ck (car chunk))
       (define image
         (compile-scheme-image (car ck) (scheme-tag-fixnum (cadr ck))))
       (define out (run-qemu image #:tag (format "~a-~a" tag i)))
       (check-true (and (regexp-match? #rx"AOK" out) #t)
                   (format "check ~a output: ~s" i out))]
      [else
       (define combined (combine-check-sources chunk))
       (define image (compile-scheme-image combined (scheme-tag-fixnum 42)))
       (define out (run-qemu image #:tag (format "~a-~a" tag i)))
       (check-true (and (regexp-match? #rx"AOK" out) #t)
                   (format "batch chunk ~a output: ~s" i out))])))

(define (chunks xs n)
  (let loop ([rest xs] [acc '()])
    (cond
      [(null? rest) (reverse acc)]
      [else
       (define-values (head tail) (split-at rest (min n (length rest))))
       (loop tail (cons head acc))])))
