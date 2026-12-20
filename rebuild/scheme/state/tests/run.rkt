#lang racket/base

;; State test runner: discovers tests/**/*.rkt under scheme/state/tests.

(require racket/list
         racket/path
         racket/system
         racket/port
         racket/string
         racket/runtime-path)

(define-runtime-path here ".")
(define tests-dir (simplify-path (path->complete-path here)))
(define scheme-root (simplify-path (build-path tests-dir 'up 'up)))

(define (rkt? p) (regexp-match? #rx"[.]rkt$" (path->string p)))
(define (walk dir)
  (append*
   (for/list ([name (in-list (directory-list dir))])
     (define p (build-path dir name))
     (cond
       [(directory-exists? p)
        (if (equal? (path->string name) "compiled") '() (walk p))]
       [(and (file-exists? p) (rkt? p)
             (not (equal? (path->string name) "run.rkt")))
        (list p)]
       [else '()]))))

(define all (sort (walk tests-dir) string<? #:key path->string))
(define passed 0)
(define failed 0)
(current-directory scheme-root)
(for ([p (in-list all)])
  (define rel (path->string (find-relative-path tests-dir p)))
  (define status #f)
  (define out (with-output-to-string
                (lambda ()
                  (define-values (proc stdout stdin stderr)
                    (parameterize ([subprocess-group-enabled #t])
                      (subprocess #f #f #f (find-executable-path "racket")
                                  (path->string p))))
                  (close-output-port stdin)
                  (display (port->string stdout))
                  (display (port->string stderr))
                  (subprocess-wait proc)
                  (set! status (subprocess-status proc)))))
  (if (and (= status 0)
           (not (string-contains? out "FAILURE"))
           (string-contains? out ": ok"))
      (begin
        (set! passed (add1 passed))
        (printf "[PASS] ~a\n" rel))
      (begin
        (set! failed (add1 failed))
        (printf "[FAIL] ~a (exit ~a)\n~a\n" rel status out))))
(printf "passed ~a, failed ~a\n" passed failed)
(exit (if (zero? failed) 0 1))
