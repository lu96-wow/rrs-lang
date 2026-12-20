#lang racket/base

;; Simple scheme test runner: discovers tests/<category>/**/*.rkt and runs each
;; in its own Racket process.  Optional category filter: -c boundary,frontend

(require racket/cmdline
         racket/list
         racket/path
         racket/system
         racket/port
         racket/string
         racket/runtime-path)

(define-runtime-path here ".")
(define tests-dir (simplify-path (path->complete-path here)))
(define scheme-root (simplify-path (build-path tests-dir 'up)))

(define categories #f)
(command-line
 #:program "run.rkt"
 #:once-each
 [("-c" "--category") c "comma-separated categories" (set! categories (string-split c ","))])

(define (rkt? p) (regexp-match? #rx"[.]rkt$" (path->string p)))
(define (walk dir)
  (append*
   (for/list ([name (in-list (directory-list dir))])
     (define p (build-path dir name))
     (cond
       [(directory-exists? p)
        (if (equal? (path->string name) "compiled") '() (walk p))]
       [(and (file-exists? p) (rkt? p)) (list p)]
       [else '()]))))

(define all
  (sort
   (append*
    (for/list ([dir (in-list (directory-list tests-dir))]
               #:when (and (directory-exists? (build-path tests-dir dir))
                           (not (equal? (path->string dir) "compiled"))
                           (not (equal? (path->string dir) "run.rkt"))))
      (define cat (path->string dir))
      (if (or (not categories) (member cat categories))
          (for/list ([p (in-list (walk (build-path tests-dir dir)))])
            (list cat p))
          '())))
   string<?
   #:key (lambda (e) (path->string (cadr e)))))

(define passed 0)
(define failed 0)
(current-directory scheme-root)
(for ([e (in-list all)])
  (define cat (car e))
  (define p (cadr e))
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
