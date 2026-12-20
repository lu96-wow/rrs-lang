#lang racket/base

;; Scoped test runner for rebuild.
;;
;; Default runs the fast non-QEMU scope.  QEMU functional groups are explicit:
;;   qemu-basic / qemu-continuation / qemu-runtime

(require racket/cmdline
         racket/list
         racket/path
         racket/port
         racket/runtime-path
         racket/string
         racket/system
         "test-plan.rkt")

(define-runtime-path here ".")
(define rebuild-root (simplify-path (build-path here 'up)))

(define list-groups? #f)
(define all? #f)
(define with-qemu? #f)
(define for-paths '())
(define requested '())

(command-line
 #:program "tests/run.rkt"
 #:once-each
 [("--list") "list atomic groups and aliases" (set! list-groups? #t)]
 [("--all") "run fast groups plus all QEMU groups" (set! all? #t)]
 [("--with-qemu") "with --for, also include routed QEMU groups" (set! with-qemu? #t)]
 #:multi
 [("--for") path "route local groups for a changed source path"
  (set! for-paths (cons path for-paths))]
 #:args rest
 (set! requested rest))

(when list-groups?
  (display (format-group-list))
  (exit 0))

(define selected-groups
  (cond
    [(pair? for-paths)
     (append (scope-groups-for for-paths)
             (if with-qemu? (scope-qemu-groups-for for-paths) '()))]
    [all? '(all)]
    [(pair? requested)
     (append* (for/list ([r (in-list requested)])
                (map string->symbol (string-split r ","))))]
    [else '(fast)]))

(define paths (resolve-groups selected-groups))

(for ([rel (in-list paths)])
  (define p (build-path rebuild-root rel))
  (unless (file-exists? p)
    (raise-arguments-error 'tests/run "test file missing" "path" rel)))

(define (test-cwd rel)
  (if (string-prefix? rel "rt/")
      (build-path rebuild-root "rt")
      (build-path rebuild-root "scheme")))

(define passed 0)
(define failed 0)

(for ([rel (in-list paths)])
  (define p (build-path rebuild-root rel))
  (define status #f)
  (define out
    (with-output-to-string
      (lambda ()
        (parameterize ([current-directory (test-cwd rel)]
                       [subprocess-group-enabled #t])
          (define-values (proc stdout stdin stderr)
            (subprocess #f #f #f
                        (find-executable-path "racket")
                        (path->string p)))
          (close-output-port stdin)
          (display (port->string stdout))
          (display (port->string stderr))
          (subprocess-wait proc)
          (set! status (subprocess-status proc))))))
  (if (and (= status 0)
           (not (string-contains? out "FAILURE"))
           (string-contains? out ": ok"))
      (begin
        (set! passed (add1 passed))
        (printf "[PASS] ~a\n" rel))
      (begin
        (set! failed (add1 failed))
        (printf "[FAIL] ~a (exit ~a)\n~a\n" rel status out))))

(printf "groups ~a: passed ~a, failed ~a\n"
        selected-groups passed failed)
(exit (if (zero? failed) 0 1))
