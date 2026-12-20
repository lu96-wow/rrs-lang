#lang racket/base

;; Parallel compiler test runner.
;;
;;   discover  -> every *.rkt under tests/<category>/
;;   precompile-> one `raco make -j N` over all discovered files
;;   run       -> one OS process per test, max threads = processor-count
;;   timeout   -> default 30s per test; timeout kills the process group
;;
;; Options:
;;   --list               list discovered tests and exit
;;   -c / --category A,B  only run categories A and B
;;   -j / --jobs N        run N tests concurrently
;;   -t / --timeout S     per-test timeout in seconds

(require racket/cmdline
         racket/list
         racket/path
         racket/place
         racket/port
         racket/runtime-path
         racket/string
         racket/system)

;; ---------------------------------------------------------------------------
;; locations

(define-runtime-path here-raw ".")
(define here (simplify-path (path->complete-path here-raw)))

(define repo-root
  (simplify-path (build-path here 'up 'up)))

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

(define default-timeout-seconds 300)
(define compile-timeout-seconds 180)

(define list-only? #f)
(define category-filter #f)
(define requested-jobs #f)
(define requested-timeout #f)

(command-line
 #:program "run.rkt"
 #:once-each
 [("--list") "list discovered tests and exit"
             (set! list-only? #t)]
 [("-c" "--category") categories "comma-separated test categories"
                      (set! category-filter (string-split categories ","))]
 [("-j" "--jobs") n "parallel test processes"
                  (set! requested-jobs (string->number n))]
 [("-t" "--timeout") n "per-test timeout in seconds (default 300)"
                     (set! requested-timeout (string->number n))])

(when (and requested-jobs
           (not (and (exact-integer? requested-jobs) (> requested-jobs 0))))
  (error 'run "jobs must be a positive integer, got ~a" requested-jobs))
(when (and requested-timeout
           (not (and (exact-integer? requested-timeout) (> requested-timeout 0))))
  (error 'run "timeout must be a positive integer, got ~a" requested-timeout))

;; ---------------------------------------------------------------------------
;; process helper (timeout + output capture)

(struct proc-result (status stdout stderr elapsed-ms timed-out?) #:transparent)
(struct test-result (file category status proc) #:transparent)
(struct test-entry (category relative-path absolute-path) #:transparent)

(define (run-process exe args timeout-seconds)
  (define start (current-inexact-milliseconds))
  (define-values (proc child-out child-in child-err)
    (parameterize ([subprocess-group-enabled #t])
      (apply subprocess #f #f #f exe args)))
  (close-output-port child-in)

  (define (start-reader port)
    (define done (make-semaphore))
    (define result-box (box ""))
    (thread (lambda ()
              (set-box! result-box
                        (with-handlers ([exn? (lambda (_e) "")])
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
;; discovery: tests/<category>/**/*.rkt

(define (rkt-file? p)
  (regexp-match? #rx"[.]rkt$" (path->string p)))

(define (walk-rkt-files dir)
  (append*
   (for/list ([name (in-list (directory-list dir))])
     (define p (build-path dir name))
     (cond
       [(directory-exists? p)
        (if (equal? (path->string name) "compiled")
            '()
            (walk-rkt-files p))]
       [(and (file-exists? p) (rkt-file? p)) (list p)]
       [else '()]))))

(define (test-entries)
  (define categories
    (for/list ([name (in-list (directory-list here))]
               #:when (let ([p (build-path here name)])
                        (and (directory-exists? p)
                             (not (equal? (path->string name) "compiled")))))
      (build-path here name)))
  (define entries
    (append*
     (for/list ([dir (in-list categories)])
       (define category (path->string (file-name-from-path dir)))
       (for/list ([p (in-list (walk-rkt-files dir))])
         (test-entry category
                     (path->string (find-relative-path here p))
                     p)))))
  (sort entries string<? #:key test-entry-relative-path))

(define all-entries (test-entries))
(when list-only?
  (for ([t (in-list all-entries)])
    (printf "~a\n" (test-entry-relative-path t)))
  (exit 0))
(define selected
  (if category-filter
      (filter (lambda (t) (member (test-entry-category t) category-filter))
              all-entries)
      all-entries))
(unless (pair? selected)
  (error 'run "no test files found under ~a/<category>/" here))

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

(define max-jobs (max 1 (processor-count)))
(define test-timeout-seconds (or requested-timeout default-timeout-seconds))
(define jobs (max 1 (min (or requested-jobs max-jobs) (length selected))))

(define (precompile!)
  (define files
    (for/list ([t (in-list selected)])
      (path->string (test-entry-absolute-path t))))
  (printf "== precompile ==\n")
  (printf "raco make -j ~a (~a files)\n" jobs (length files))
  (flush-output)
  (define r (run-process raco-exe
                         (append (list "make" "-j" (number->string jobs)) files)
                         compile-timeout-seconds))
  (cond
    [(proc-result-timed-out? r)
     (printf "precompile timed out after ~as\n" compile-timeout-seconds)
     (display-process-output r)
     (exit 1)]
    [(eqv? 0 (proc-result-status r))
     (printf "precompiled in ~as\n\n" (format-seconds (proc-result-elapsed-ms r)))]
    [else
     (printf "precompile failed (status ~a)\n" (proc-result-status r))
     (display-process-output r)
     (exit 1)]))

;; ---------------------------------------------------------------------------
;; run

(define (execute-test t)
  (with-handlers
      ([exn? (lambda (e)
               (test-result t (test-entry-category t) 'error
                            (proc-result #f "" (exn-message e) 0 #f)))])
    (define r (run-process racket-exe
                           (list (path->string (test-entry-absolute-path t)))
                           test-timeout-seconds))
    (define status
      (cond
        [(proc-result-timed-out? r) 'timeout]
        [(not (eqv? 0 (proc-result-status r))) 'fail]
        [(regexp-match? #rx"FAILURE" (proc-result-stdout r)) 'fail]
        [(regexp-match? #rx"FAILURE" (proc-result-stderr r)) 'fail]
        [else 'pass]))
    (test-result t (test-entry-category t) status r)))

(define (status-label s)
  (case s
    [(pass) "PASS"]
    [(timeout) "TIMEOUT"]
    [(fail) "FAIL"]
    [else "ERROR"]))

(define (report-result r)
  (define t (test-result-file r))
  (define p (test-result-proc r))
  (printf "[~a] ~a  ~as\n"
          (status-label (test-result-status r))
          (test-entry-relative-path t)
          (format-seconds (proc-result-elapsed-ms p)))
  (unless (eq? (test-result-status r) 'pass)
    (display-process-output p))
  (flush-output))

(define (run-all selected jobs)
  (define work (make-channel))
  (define results (make-channel))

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

(current-directory repo-root)
(precompile!)

(printf "== run ==\n")
(printf "~a test(s), ~a process(es), ~as timeout each\n\n"
        (length selected) jobs test-timeout-seconds)
(flush-output)

(define start (current-inexact-milliseconds))
(define results (run-all selected jobs))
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
