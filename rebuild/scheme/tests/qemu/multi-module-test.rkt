#lang racket/base

;; Scheme multi-module frontend: value require/provide projection, selector
;; operators, re-export, conflicts, replace, topology, and cross-module QEMU.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/list
         racket/path
         racket/port
         "../../../rt/compiler/common/api.rkt"
         "../../../rt/compiler/common/diagnostic.rkt"
         "../../../rt/compiler/macro/api.rkt"
         "../../../rt/compiler/core/api.rkt"
         "../../compiler/api.rkt"
         "../../compiler/driver.rkt")

(define (diag-msgs ds) (map diagnostic-msg ds))

(define (expand-source src)
  (define world (make-scope-world))
  (define forms (read-program-string src))
  (define program (expand-program forms #:scope-world world))
  (values program world))

(define (analyze-multi src entry)
  (define-values (program world) (expand-source src))
  (analyze-scheme-program program (entry-module entry)
                          #:scope-world world))

(define (find-fun core label)
  (findf (lambda (f) (equal? label (core-fun-label f)))
         (core-module-funs core)))

(define (run-qemu image tag)
  (define path
    (build-path (find-system-path 'temp-dir)
                (format "lang-scheme-multi-~a.bin" tag)))
  (call-with-output-file path #:exists 'replace
    (lambda (out) (write-bytes (image->bytes image) out)))
  (define qemu-exe
    (or (find-executable-path "qemu-system-riscv64")
        (error 'qemu "qemu-system-riscv64 not found")))
  (define-values (proc stdout stdin stderr)
    (parameterize ([subprocess-group-enabled #t])
      (subprocess #f #f #f qemu-exe
                  "-machine" "virt" "-nographic" "-bios" "none"
                  "-kernel" (path->string path))))
  (close-output-port stdin)
  (define out-box (box ""))
  (define done (make-semaphore))
  (thread (lambda ()
            (with-handlers ([exn? (lambda (_e) (void))])
              (let loop ()
                (define c (read-char stdout))
                (unless (eof-object? c)
                  (set-box! out-box (string-append (unbox out-box) (string c)))
                  (loop))))
            (semaphore-post done)))
  (let loop ([n 0])
    (define o (unbox out-box))
    (unless (or (regexp-match? #rx"AOK" o)
                (regexp-match? #rx"TRAP" o)
                (>= n 40))
      (sleep 0.05)
      (loop (add1 n))))
  (when (eq? 'running (subprocess-status proc))
    (subprocess-kill proc #t))
  (subprocess-wait proc)
  (sync/timeout 5 (semaphore-peek-evt done))
  (unbox out-box))

;; ---------------------------------------------------------------------------
;; provider-first module analysis, cross-module function/global labels

(define basic-src
  "(module lib scheme
     (define base 10)
     (define (add x y) (+ x y))
     (provide base add))
   (module app scheme
     (require (rename-in lib [add plus] [base origin]))
     (define (main) (plus origin 32)))")

(define-values (basic-a basic-d) (analyze-multi basic-src 'app))
(check-equal? (diag-msgs basic-d) '())
(check-true (scheme-program-analysis? basic-a))
(check-equal? (scheme-program-analysis-entry-path basic-a) 'app)
(check-equal? (s-entry-label (scheme-program-analysis-entry basic-a)) '(app main))
(check-equal? (map car (scheme-program-analysis-modules basic-a)) '(lib app))
(define basic-core (scheme-program-analysis-core-module basic-a))
(check-equal? (verify-core basic-core) '())
(check-not-false (find-fun basic-core '(lib add)))
(check-not-false (find-fun basic-core '(app main)))
;; cross-module global label is the provider's module-qualified global
(define basic-global-labels (map core-global-label (core-module-globals basic-core)))
(check-not-false (member '(lib base) basic-global-labels))
(check-equal? (length basic-global-labels)
              (length (remove-duplicates basic-global-labels)))

(define lib-analysis (cadr (assoc 'lib (scheme-program-analysis-modules basic-a))))
(define lib-decls (s-analysis-declarations lib-analysis))
(check-equal? (map scheme-fun-decl-name (scheme-declarations-funs lib-decls))
              '(add))
(check-equal? (map scheme-export-decl-name (scheme-declarations-exports lib-decls))
              '(base add))
(define app-analysis (cadr (assoc 'app (scheme-program-analysis-modules basic-a))))
(define app-decls (s-analysis-declarations app-analysis))
(check-equal? (map scheme-import-decl-local (scheme-declarations-imports app-decls))
              '(plus origin))

;; ---------------------------------------------------------------------------
;; rename-out / prefix-out / all-from-out / only-in / except-in re-export

(define reexport-src
  "(module lib scheme
     (define base 10)
     (define (add x y) (+ x y))
     (provide base add))
   (module mid scheme
     (require (rename-in lib [add plus] [base origin]))
     (provide (rename-out [plus add2]) (prefix-out p: origin)))
   (module app scheme
     (require (rename-in mid [add2 plus] [p:origin p:origin]))
     (define (main) (plus p:origin 32)))")

(define-values (re-a re-d) (analyze-multi reexport-src 'app))
(check-equal? (diag-msgs re-d) '())
(check-equal? (verify-core (scheme-program-analysis-core-module re-a)) '())
(check-not-false (find-fun (scheme-program-analysis-core-module re-a) '(lib add)))

(define all-from-src
  "(module lib scheme
     (define (inc x) (+ x 1))
     (provide inc))
   (module mid scheme
     (require lib)
     (provide (all-from-out lib)))
   (module app scheme
     (require mid)
     (define (main) (inc 41)))")
(define-values (af-a af-d) (analyze-multi all-from-src 'app))
(check-equal? (diag-msgs af-d) '())
(check-equal? (verify-core (scheme-program-analysis-core-module af-a)) '())

(define selector-src
  "(module lib scheme
     (define a 1)
     (define b 2)
     (define (f) 3)
     (provide a b f))
   (module app scheme
     (require (only-in lib a)
              (except-in lib f))
     (define (main) (+ a b)))")
(define-values (sel-a sel-d) (analyze-multi selector-src 'app))
(check-equal? (diag-msgs sel-d) '())
(define sel-app-decls
  (s-analysis-declarations
   (cadr (assoc 'app (scheme-program-analysis-modules sel-a)))))
(check-equal? (map scheme-import-decl-local
                   (scheme-declarations-imports sel-app-decls))
              '(a b))

;; ---------------------------------------------------------------------------
;; conflicts, missing exports, cycles, provide replace

(define-values (missing-a missing-d)
  (analyze-multi
   "(module lib scheme (define (f) 1) (provide f))
    (module app scheme
      (require (only-in lib (value missing)))
      (define (main) 0))"
   'app))
(check-false missing-a)
(check-true (ormap (lambda (s) (regexp-match? #rx"no such value export: missing" s))
                   (diag-msgs missing-d)))

(define-values (conflict-a conflict-d)
  (analyze-multi
   "(module l1 scheme (define (f) 1) (provide f))
    (module l2 scheme (define (f) 2) (provide f))
    (module app scheme (require l1 l2) (define (main) (f)))"
   'app))
(check-false conflict-a)
(check-true (ormap (lambda (s) (regexp-match? #rx"conflicting value imports for f" s))
                   (diag-msgs conflict-d)))

(define-values (local-conflict-a local-conflict-d)
  (analyze-multi
   "(module lib scheme (define x 1) (provide x))
    (module app scheme (require lib) (define x 2) (define (main) x))"
   'app))
(check-false local-conflict-a)
(check-true (ormap (lambda (s) (regexp-match? #rx"import conflicts with local definition: x" s))
                   (diag-msgs local-conflict-d)))

(define-values (cycle-a cycle-d)
  (analyze-multi
   "(module a scheme (require (only-in b (value fb))) (define (fa) (fb)) (provide fa))
    (module b scheme (require (only-in a (value fa))) (define (fb) (fa)) (provide fb))"
   'a))
(check-false cycle-a)
(check-true (ormap (lambda (s) (regexp-match? #rx"module dependency cycle" s))
                   (diag-msgs cycle-d)))

(define-values (replace-a replace-d)
  (analyze-multi
   "(module lib scheme
      (define a 1)
      (define b 2)
      (provide a)
      (replace (provide (rename-out [b a]))))
    (module app scheme (require lib) (define (main) a))"
   'app))
(check-equal? (diag-msgs replace-d) '())
(define replace-lib-decls
  (s-analysis-declarations
   (cadr (assoc 'lib (scheme-program-analysis-modules replace-a)))))
(check-equal? (map scheme-export-decl-key
                   (scheme-declarations-exports replace-lib-decls))
              '((scheme-module-ref lib b)))

;; ---------------------------------------------------------------------------
;; cross-module execution: function call, global read/set!, and QEMU run

(define qemu-src
  "(module lib scheme
     (define g 40)
     (define (bump) (begin (set! g (+ g 1)) g))
     (provide g bump))
   (module app scheme
     (require lib)
     (define (main)
       (if (= (bump) g) 42 0)))")

(define comp (compile-scheme-source qemu-src 'multi #:expected (scheme-tag-fixnum 42)))
(check-equal? (scheme-compilation-entry comp) '(app main))
(check-equal? (verify-core (scheme-compilation-core-module comp)) '())
(check-regexp-match #rx"AOK" (run-qemu (scheme-compilation-image comp) "run"))

;; ---------------------------------------------------------------------------
;; file-level multi-module scheme requires (non-entry module provider-first)

(define dir (make-temporary-file "lang-scheme-multi-~a" 'directory))
(define lib-path (build-path dir "lib.scm"))
(define app-path (build-path dir "app.scm"))
(call-with-output-file lib-path #:exists 'replace
  (lambda (out)
    (display
     "scheme\n(define base 41)\n(define (inc x) (+ x 1))\n(provide base inc)\n"
     out)))
(call-with-output-file app-path #:exists 'replace
  (lambda (out)
    (display
     "scheme\n(require \"lib.scm\")\n(define (main) (inc base))\n"
     out)))
(define file-comp
  (compile-scheme-file app-path #:expected (scheme-tag-fixnum 42)))
(check-regexp-match #rx"AOK" (run-qemu (scheme-compilation-image file-comp) "file"))
(delete-directory/files dir)

(printf "tests/scheme/multi-module: ok\n")
