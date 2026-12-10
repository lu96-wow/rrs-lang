#lang racket/base

;; 测试入口：按类型分组，预编译后每个文件一个进程并行跑。
;;
;; 用法：
;;   racket compiler/tests/run.rkt                 ; 全部类型
;;   racket compiler/tests/run.rkt unit integration ; 指定类型
;;   racket compiler/tests/run.rkt --fast          ; 跳过 QEMU e2e
;;   racket compiler/tests/run.rkt -j 8 e2e        ; 只跑 e2e，8 进程
;;   racket compiler/tests/run.rkt --no-build unit  ; 不跑 raco make
;;
;; 类型：
;;   unit         scheme / rt / modules / layout 的单元测试
;;   integration  driver 多模块编排
;;   arch         层间依赖 DAG
;;   e2e          QEMU 串口端到端（每个用例子进程独立、并行）

(require racket/cmdline
         racket/file
         racket/list
         racket/path
         racket/place
         racket/string
         racket/system
         racket/runtime-path)

(define-runtime-path here ".")
(define compiler-root (simplify-path (path->complete-path (build-path here ".."))))

;; 路径相对 compiler/。
(define group-paths
  (hash 'unit '("tests/scheme" "tests/rt" "tests/asm" "tests/modules" "tests/layout")
        'integration '("tests/driver")
        'arch '("tests/arch-test.rkt")
        'e2e '("tests/e2e")))

(define group-order '(unit integration arch e2e))

(define (default-jobs)
  ;; 测试进程大多在等 I/O/QEMU；适当超配比 CPU 核数更快。
  (min 8 (max 4 (* 2 (processor-count)))))

(define jobs (default-jobs))
(define build? #t)
(define fast? #f)
(define requested-names '())

(define (parse-jobs s)
  (define n (string->number s))
  (unless (and n (exact-positive-integer? n))
    (error 'run "invalid job count: ~a" s))
  n)

(command-line
 #:program "racket compiler/tests/run.rkt"
 #:once-each
 [("-j" "--jobs") n "并行进程数（默认 min(8, 2×CPU)）"
                  (set! jobs (parse-jobs n))]
 [("--fast") "跳过 e2e（QEMU）" (set! fast? #t)]
 [("--no-build") "跳过 raco make 预编译" (set! build? #f)]
 #:args names
 (set! requested-names names))

(define (select-groups names)
  (define (fast-groups)
    (filter (lambda (g) (not (eq? g 'e2e))) group-order))
  (cond
    [(null? names)
     (if fast? (fast-groups) group-order)]
    [else
     (define groups
       (append*
        (for/list ([name (in-list names)])
          (cond
            [(equal? name "all") group-order]
            [(equal? name "fast") (fast-groups)]
            [else (list (string->symbol name))]))))
     (for ([g (in-list groups)])
       (unless (hash-has-key? group-paths g)
         (error 'run "unknown test type: ~a" g)))
     (remove-duplicates groups)]))

(define selected (select-groups requested-names))

(define (rkt-files p)
  (cond
    [(directory-exists? p)
     (for/list ([f (in-directory p)]
                #:when (and (file-exists? f)
                            (equal? (path-get-extension f) #".rkt")))
       f)]
    [(file-exists? p) (list p)]
    [else (error 'run "missing test path: ~a" p)]))

(define (test-file? p)
  (regexp-match? #rx"-test\\.rkt$" (path->string p)))

(define selected-paths
  (append*
   (for/list ([g (in-list selected)])
     (for/list ([rel (in-list (hash-ref group-paths g))])
       (build-path compiler-root rel)))))

(define all-files (remove-duplicates (append* (map rkt-files selected-paths))))
(define test-files (filter test-file? all-files))

(unless (pair? test-files)
  (error 'run "no test files selected"))

(define raco (find-executable-path "raco"))
(unless raco
  (error 'run "raco not found"))

(define started (current-inexact-milliseconds))
(define (elapsed)
  (/ (- (current-inexact-milliseconds) started) 1000.0))

(define (run-raco . args)
  (apply system*/exit-code raco
         (map (lambda (a) (if (path? a) (path->string a) a)) args)))

(when build?
  (printf "== build: raco make -j ~a（~a 文件）\n" jobs (length all-files))
  (define code
    (apply run-raco "make" "-j" (number->string jobs)
           (map path->string all-files)))
  (unless (zero? code)
    (eprintf "run.rkt: build failed (~a)\n" code)
    (exit code)))

(printf "== test: ~a 类型 / ~a 文件 / ~a 进程\n"
        (string-join (map symbol->string selected) ",")
        (length test-files)
        jobs)

(define test-code
  (apply run-raco "test" "--process" "-j" (number->string jobs)
         (map path->string test-files)))

(printf "== done: ~a（~a 秒）\n"
        (if (zero? test-code) "ok" (format "FAILED (~a)" test-code))
        (real->decimal-string (elapsed) 2))

(exit test-code)
