#lang racket/base
(require "../common/api.rkt" "../core/api.rkt")
(require "../types/api.rkt")

;; Parallel test runner.
;;
;;   classify  -> manifest.rkt groups tests by compiler layer
;;   precompile-> one `raco make -j N` over the selected test files
;;   run       -> one OS process per test, executed by a worker pool
;;   timeout   -> every test process gets default-timeout-seconds (30s) and is
;;                killed (with its process group) when the limit expires
;;
;; Usage:
;;   racket compiler/tests/run.rkt [-c CATEGORY]... [-j N] [-t SECONDS]
;;                                [--no-compile] [--compile-only] [-v]
;;                                [--list] [TEST]...
;;
;; Must run from anywhere; the runner changes to the repository root so tests
;; that read examples/ (program-test.rkt) see the same files as the CLI.

(require racket/cmdline
         racket/list
         racket/path
         racket/place
         racket/port
         racket/string
         racket/system
         "manifest.rkt")

;; ---------------------------------------------------------------------------
;; locations

(define here
  (path-only (path->complete-path (find-system-path 'run-file))))
(define repo-root
  (simplify-path (build-path here 'up 'up)))
(define tests-dir here)

(define racket-exe
  (or (find-executable-path "racket")
      (path->complete-path (find-system-path 'exec-file))))

(define (sibling-executable name)
  (define p (build-path (path-only racket-exe) name))
  (and (file-exists? p) p))

(define raco-exe
  (or (sibling-executable "raco")
      (sibling-executable "raco.exe")
      (find-executable-path "raco")
      (find-executable-path "raco.exe")
      (error 'run "cannot find raco next to ~a" racket-exe)))

;; ---------------------------------------------------------------------------
;; process helper (timeout + output capture)

(struct proc-result (status stdout stderr elapsed-ms timed-out?) #:transparent)
(struct test-result (test status proc) #:transparent)

(define (run-process exe args timeout-seconds)
  (define start (current-inexact-milliseconds))
  (define-values (proc child-out child-in child-err)
    ;; A separate process group lets a timeout kill grandchildren too.
    (parameterize ([subprocess-group-enabled #t])
      (apply subprocess #f #f #f exe args)))
  (close-output-port child-in)

  ;; Read a pipe in a thread and signal completion with a semaphore.  This is
  ;; safe to combine with sync/timeout, and avoids pipe-buffer deadlock when
  ;; the child writes more than one pipe buffer before exiting.
  (define (start-reader port)
    (define done (make-semaphore))
    (define result-box (box ""))
    (thread (lambda ()
              (set-box! result-box
                        (with-handlers ([exn? (lambda (e) "")])
                          (port->string port)))
              (semaphore-post done)))
    (cons result-box done))
  (define out-reader (start-reader child-out))
  (define err-reader (start-reader child-err))

  (define done (make-semaphore))
  (thread (lambda ()
            (subprocess-wait proc)
            (semaphore-post done)))

  (define finished? (sync/timeout timeout-seconds (semaphore-peek-evt done)))
  (unless finished?
    ;; The child may have exited between the timeout and the kill.
    (when (eq? 'running (subprocess-status proc))
      (subprocess-kill proc #t))
    (subprocess-wait proc))
  (define elapsed-ms (- (current-inexact-milliseconds) start))

  (define (drain reader)
    (define result-box (car reader))
    (define done (cdr reader))
    (if (sync/timeout (if finished? 30 5) (semaphore-peek-evt done))
        (unbox result-box)
        ""))
  (define stdout (drain out-reader))
  (define stderr (drain err-reader))

  (proc-result (subprocess-status proc) stdout stderr elapsed-ms (not finished?)))

;; ---------------------------------------------------------------------------
;; command line

(define jobs-opt #f)
(define timeout-opt default-timeout-seconds)
(define compile-timeout-opt 180)
(define category-opts '())
(define no-compile? #f)
(define compile-only? #f)
(define verbose? #f)
(define list? #f)
(define name-opts '())

(define (positive-integer! what s)
  (define n (string->number s))
  (unless (and n (exact-integer? n) (positive? n))
    (printf "~a must be a positive integer, got: ~a\n" what s)
    (exit 2))
  n)

(command-line
 #:program "compiler/tests/run.rkt"
 #:once-each
 [("-l" "--list") "list tests and exit"
  (set! list? #t)]
 [("-j" "--jobs") n "parallel test processes"
  (set! jobs-opt (positive-integer! "--jobs" n))]
 [("-t" "--timeout") n "per-test timeout in seconds"
  (set! timeout-opt (positive-integer! "--timeout" n))]
 [("--compile-timeout") n "precompile timeout in seconds"
  (set! compile-timeout-opt (positive-integer! "--compile-timeout" n))]
 [("--no-compile") "skip precompilation"
  (set! no-compile? #t)]
 [("--compile-only") "precompile the selection and exit"
  (set! compile-only? #t)]
 [("-v" "--verbose") "show output of passing tests"
  (set! verbose? #t)]
 #:multi
 [("-c" "--category") c "only run category CAT"
  (set! category-opts
        (append category-opts
                (for/list ([s (in-list (string-split c ","))]
                           #:unless (string=? (string-trim s) ""))
                  (string-trim s))))]
 #:args names
 (set! name-opts names))

;; ---------------------------------------------------------------------------
;; selection

(define known-categories (for/list ([c (in-list categories)]) (car c)))
(define known-names (for/list ([t (in-list tests)]) (symbol->string (test-name t))))

(define selected-categories
  (for/list ([s (in-list category-opts)])
    (define c (string->symbol s))
    (unless (memq c known-categories)
      (printf "unknown category: ~a\nknown categories: ~a\n"
              s (string-join (for/list ([x known-categories]) (symbol->string x)) ", "))
      (exit 2))
    c))

(for ([n (in-list name-opts)])
  (unless (or (member n known-names) (findf (lambda (t) (string=? n (test-file t))) tests))
    (printf "unknown test: ~a\nknown tests: ~a\n" n (string-join known-names ", "))
    (exit 2)))

(define selected
  (for/list ([t (in-list tests)]
             #:when (and (or (null? selected-categories)
                             (memq (test-category t) selected-categories))
                         (or (null? name-opts)
                             (member (symbol->string (test-name t)) name-opts)
                             (member (test-file t) name-opts))))
    t))

(define (print-test-list)
  (for ([c (in-list categories)])
    (define cat (car c))
    (define desc (cdr c))
    (define in-cat
      (for/list ([t (in-list selected)]
                 #:when (eq? (test-category t) cat))
        t))
    (when (or (null? selected-categories) (pair? in-cat))
      (printf "~a — ~a\n" cat desc)
      (for ([t (in-list in-cat)])
        (printf "  ~a~a~a\n"
                (symbol->string (test-name t))
                (make-string (max 1 (- 24 (string-length (symbol->string (test-name t))))) #\space)
                (test-file t))))
    (newline)))

(when list?
  (print-test-list)
  (exit 0))

(when (null? selected)
  (printf "no tests selected\n")
  (exit 2))

;; ---------------------------------------------------------------------------
;; precompile

(define (format-seconds ms)
  (real->decimal-string (/ ms 1000.0) 2))

(define (display-process-output r)
  (define out (proc-result-stdout r))
  (define err (proc-result-stderr r))
  (unless (string=? out "")
    (printf "--- stdout ---\n~a" out)
    (unless (string-suffix? out "\n") (newline)))
  (unless (string=? err "")
    (printf "--- stderr ---\n~a" err)
    (unless (string-suffix? err "\n") (newline))))

(define (precompile! selected jobs)
  (define files
    (for/list ([t (in-list selected)])
      (path->string
       (find-relative-path repo-root
                           (build-path tests-dir (test-file t))))))
  (printf "== precompile ==\n")
  (printf "raco make -j ~a (~a test files)\n" jobs (length files))
  (flush-output)
  (define r
    (run-process raco-exe
                 (append (list "make" "-j" (number->string jobs)) files)
                 compile-timeout-opt))
  (cond
    [(proc-result-timed-out? r)
     (printf "precompile timed out after ~as\n" compile-timeout-opt)
     (display-process-output r)
     (exit 1)]
    [(eqv? 0 (proc-result-status r))
     (printf "precompiled ~a test files in ~as\n\n"
             (length files) (format-seconds (proc-result-elapsed-ms r)))]
    [else
     (printf "precompile failed (status ~a)\n" (proc-result-status r))
     (display-process-output r)
     (exit 1)]))

;; ---------------------------------------------------------------------------
;; run

(define (execute-test t)
  (with-handlers ([exn? (lambda (e)
                          (test-result
                           t 'error
                           (proc-result #f "" (exn-message e) 0 #f)))])
    (define path (build-path tests-dir (test-file t)))
    (define r (run-process racket-exe (list (path->string path)) timeout-opt))
    (define status
      (cond
        [(proc-result-timed-out? r) 'timeout]
        [(not (eqv? 0 (proc-result-status r))) 'fail]
        ;; rackunit 的 check-* 失败不会改变进程退出码，只打印 FAILURE。
        [(regexp-match? #rx"FAILURE" (proc-result-stdout r)) 'fail]
        [(regexp-match? #rx"FAILURE" (proc-result-stderr r)) 'fail]
        [else 'pass]))
    (test-result t status r)))

(define (status-label s)
  (case s
    [(pass) "PASS"]
    [(timeout) "TIMEOUT"]
    [(fail) "FAIL"]
    [else "ERROR"]))

(define (report-result r)
  (define t (test-result-test r))
  (define p (test-result-proc r))
  (printf "[~a] ~a/~a  ~as\n"
          (status-label (test-result-status r))
          (test-category t)
          (test-name t)
          (format-seconds (proc-result-elapsed-ms p)))
  (when (or verbose? (not (eq? (test-result-status r) 'pass)))
    (display-process-output p))
  (flush-output))

(define (run-all selected jobs)
  (define work (make-channel))
  (define results (make-channel))

  ;; Workers first, then a feeder thread: Racket channels are synchronous, so
  ;; the main thread must be free to consume results while tasks are queued.
  (for ([_ (in-range jobs)])
    (thread
     (lambda ()
       (let loop ()
         (define t (channel-get work))
         (when t
           (channel-put results (execute-test t))
           (loop))))))

  (thread
   (lambda ()
     (for ([t (in-list selected)]) (channel-put work t))
     (for ([_ (in-range jobs)]) (channel-put work #f))))

  (for/fold ([acc '()]) ([_ (in-range (length selected))])
    (define r (channel-get results))
    (report-result r)
    (cons r acc)))

;; ---------------------------------------------------------------------------

(define requested-jobs
  (or jobs-opt (processor-count) 1))
(define effective-jobs
  (max 1 (min requested-jobs (length selected))))

(current-directory repo-root)

(unless no-compile?
  (precompile! selected effective-jobs))

(when compile-only?
  (exit 0))

(printf "== run ==\n")
(printf "~a test(s), ~a process(es), ~as timeout each\n\n"
        (length selected) effective-jobs timeout-opt)
(flush-output)

(define start (current-inexact-milliseconds))
(define results (run-all selected effective-jobs))
(define wall-ms (- (current-inexact-milliseconds) start))

(define (count-status status)
  (count (lambda (r) (eq? (test-result-status r) status)) results))

(define passed (count-status 'pass))
(define failed (count-status 'fail))
(define timed-out (count-status 'timeout))
(define errored (count-status 'error))

(printf "\n== summary ==\n")
(printf "passed ~a, failed ~a, timeout ~a, error ~a  (wall ~as)\n"
        passed failed timed-out errored (format-seconds wall-ms))

(exit (if (zero? (+ failed timed-out errored)) 0 1))
