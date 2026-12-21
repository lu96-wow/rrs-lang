#lang racket/base

;; Category test runner for rebuild tests.
;;
;; Discovers rebuild/tests/<category>/**/*.rkt, runs each test file in its own
;; Racket process, and expects exit code 0 plus a `: ok` marker in stdout.
;; QEMU tests live in the optional `qemu` category and are excluded by default.

(require racket/file
         racket/list
         racket/path
         racket/port
         racket/string
         racket/runtime-path)

(define-runtime-path tests-dir-raw ".")
(define tests-dir (simplify-path tests-dir-raw #f))

(define base-categories '(info frontend rt backend driver syntax scheme))
(define optional-categories '(qemu))

(define (rkt-files-in dir)
  (define all
    (if (directory-exists? dir)
        (let loop ([d dir])
          (append*
           (for/list ([p (in-list (directory-list d))])
             (define full (build-path d p))
             (cond
               [(directory-exists? full) (loop full)]
               [(regexp-match? #rx"[.]rkt$" (path->string p)) (list full)]
               [else '()]))))
        '()))
  (sort all string<? #:key path->string))

(define (category-files categories)
  (append*
   (for/list ([cat (in-list categories)])
     (for/list ([p (in-list (rkt-files-in
                             (build-path tests-dir (symbol->string cat))))])
       (cons cat p)))))

(define (run-one file)
  (define-values (proc stdout stdin stderr)
    (subprocess #f #f #f
                (find-executable-path "racket")
                (path->string file)))
  (close-output-port stdin)
  (define out-box (box ""))
  (define err-box (box ""))
  (define t-out
    (thread (lambda ()
              (with-handlers ([exn? (lambda (_e) (void))])
                (set-box! out-box (port->string stdout))))))
  (define t-err
    (thread (lambda ()
              (with-handlers ([exn? (lambda (_e) (void))])
                (set-box! err-box (port->string stderr))))))
  (subprocess-wait proc)
  (thread-wait t-out)
  (thread-wait t-err)
  (values (subprocess-status proc)
          (unbox out-box)
          (unbox err-box)))

(define (main args)
  (define-values (categories list-only?)
    (cond
      [(member "--list" args)
       (values (append base-categories optional-categories) #t)]
      [(member "--all" args)
       (values (append base-categories optional-categories) #f)]
      [(pair? args)
       (values (map string->symbol args) #f)]
      [else
       (values base-categories #f)]))
  (define files (category-files categories))
  (when list-only?
    (for ([cat (in-list categories)])
      (define fs (rkt-files-in (build-path tests-dir (symbol->string cat))))
      (printf "~a: ~a\n" cat (length fs))
      (for ([f (in-list fs)])
        (printf "  ~a\n" (path->string (find-relative-path tests-dir f)))))
    (exit 0))
  (when (null? files)
    (eprintf "no test files found for categories: ~a\n"
             (map symbol->string categories))
    (exit 1))
  (define failed '())
  (for ([entry (in-list files)])
    (define cat (car entry))
    (define file (cdr entry))
    (define rel (path->string (find-relative-path tests-dir file)))
    (printf "RUN ~a/~a ... " cat rel)
    (flush-output)
    (define-values (status out err) (run-one file))
    (define passed? (and (equal? status 0)
                         (regexp-match? #rx": ok" out)))
    (if passed?
        (printf "ok\n")
        (begin
          (printf "FAIL (exit ~a)\n" status)
          (unless (string=? out "")
            (printf "--- stdout ---\n~a\n" out))
          (unless (string=? err "")
            (printf "--- stderr ---\n~a\n" err))
          (set! failed (cons (cons cat rel) failed)))))
  (cond
    [(null? failed)
     (printf "~a test file(s): ok\n" (length files))
     (exit 0)]
    [else
     (printf "~a test file(s) failed:\n" (length failed))
     (for ([f (in-list (reverse failed))])
       (printf "  ~a/~a\n" (car f) (cdr f)))
     (exit 1)]))

(module+ main
  (exit (main (vector->list (current-command-line-arguments)))))
