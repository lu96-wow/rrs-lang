#lang racket/base

;; Scoped test runner for rebuild.
;;
;; Policy: 非必要不运行大部分测试，只运行与当前修改相关的测试。
;; With no explicit arguments, the runner inspects git changes under rebuild/
;; and routes only those paths to the minimal fast test groups.  Broad scopes
;; remain explicit (`fast`, a group name, or `--all`); QEMU groups stay opt-in
;; and are attached from changed paths with `--with-qemu`.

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
(define repo-root (simplify-path (build-path rebuild-root 'up)))

(define (under-rebuild? p)
  (and (>= (string-length p) (string-length "rebuild/"))
       (equal? (substring p 0 (string-length "rebuild/")) "rebuild/")))

(define (git-changed-paths)
  ;; Union of staged/unstaged changes against HEAD plus untracked files, scoped
  ;; to rebuild/.  Returns paths relative to the repository root so test-plan's
  ;; normalize-path can strip the leading `rebuild/`.
  (define git (find-executable-path "git"))
  (and git
       (let-values ([(proc stdout stdin stderr)
                     (subprocess #f #f #f git "-C" (path->string repo-root)
                                 "status" "--porcelain")])
         (close-output-port stdin)
         (define out (port->string stdout))
         (define _err (port->string stderr))
         (subprocess-wait proc)
         (if (not (zero? (or (subprocess-status proc) 1)))
             '()
             (filter
              under-rebuild?
              (for/list ([line (in-list (string-split out "\n"))]
                         #:when (>= (string-length line) 4))
                (define rest (substring line 3))
                ;; Rename entries are `old -> new`.
                (let ([i (string-contains? rest " -> ")])
                  (if i
                      (list->string (drop (string->list rest) (+ i 4)))
                      rest))))))))

(define list-groups? #f)
(define all? #f)
(define with-qemu? #f)
(define no-compile? #f)
(define for-paths '())
(define requested '())

(command-line
 #:program "tests/run.rkt"
 #:once-each
 [("--list") "list atomic groups and aliases" (set! list-groups? #t)]
 [("--all") "run fast groups plus all QEMU groups" (set! all? #t)]
 [("--with-qemu") "with --for, also include routed QEMU groups" (set! with-qemu? #t)]
 [("--no-compile") "skip raco make dependency bytecode precompilation"
  (set! no-compile? #t)]
 #:multi
 [("--for") path "route local groups for a changed source path"
  (set! for-paths (cons path for-paths))]
 #:args rest
 (set! requested rest))

(when list-groups?
  (display (format-group-list))
  (exit 0))

(define auto? (and (not all?) (null? requested) (null? for-paths)))
(define auto-paths (if auto? (git-changed-paths) '()))

(define selected-groups*
  (cond
    [(pair? for-paths)
     (append (scope-groups-for for-paths)
             (if with-qemu? (scope-qemu-groups-for for-paths) '()))]
    [all? '(all)]
    [(pair? requested)
     (append* (for/list ([r (in-list requested)])
                (map string->symbol (string-split r ","))))]
    [else
     (define gs
       (append (scope-groups-for auto-paths)
               (if with-qemu? (scope-qemu-groups-for auto-paths) '())))
     (if (null? gs) 'none gs)]))

(define selected-groups
  (if (eq? selected-groups* 'none)
      'none
      (remove-duplicates selected-groups*)))

(when (or all? (memq 'fast selected-groups))
  (eprintf "hint: 非必要不运行大部分测试；日常优先默认变更路由或 --for <path>。\n"))

(when auto?
  (printf "tests/run: changed paths under rebuild/: ~a\n"
          (if (null? auto-paths) 'none auto-paths)))

(when (eq? selected-groups 'none)
  (printf "tests/run: no changed paths map to tests; nothing to run.\n")
  (eprintf "hint: 只跑修改相关测试。可用 --for <path>、指定 group、或显式 fast/--all。\n")
  (exit 0))

(define paths (resolve-groups selected-groups))

(for ([rel (in-list paths)])
  (define p (build-path rebuild-root rel))
  (unless (file-exists? p)
    (raise-arguments-error 'tests/run "test file missing" "path" rel)))

(define (test-cwd rel)
  (if (string-prefix? rel "rt/")
      (build-path rebuild-root "rt")
      (build-path rebuild-root "scheme")))

;; Racket loads .rkt source (and re-expands its module graph) on every test
;; process when no compiled/*.zo cache exists.  Compile the selected test files
;; and their shared dependencies once so each isolated test process only loads
;; bytecode.  Compiled outputs are gitignored; repeated runs are incremental.
(unless (or no-compile? (null? paths))
  (define raco (or (find-executable-path "raco")
                   (error 'tests/run "raco not found")))
  (define ok?
    (parameterize ([current-directory rebuild-root])
      (apply system* raco "make"
             (map (lambda (rel) (path->string (build-path rebuild-root rel)))
                  paths))))
  (unless ok?
    (eprintf "tests/run: raco make failed\n")
    (exit 1)))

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
