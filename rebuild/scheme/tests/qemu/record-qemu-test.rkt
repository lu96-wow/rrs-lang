#lang racket/base

;; Scheme record/type space: define-struct (macro -> #%define-struct),
;; deterministic compile-time type codes (>=32), constructor/predicate/accessors
;; lowered to rt object helpers, cross-module type/value provide/require,
;; struct-out, GC relocation, and wrong-type traps.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/path
         racket/string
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

(define (module-decls analysis path)
  (s-analysis-declarations
   (cadr (assoc path (scheme-program-analysis-modules analysis)))))

(define (compile-scheme-image src expected-tagged)
  (define c (compile-scheme-source src 'm #:expected expected-tagged))
  (scheme-compilation-image c))

(define (run-qemu image tag)
  (define path
    (build-path (find-system-path 'temp-dir)
                (format "rt-compiler-scheme-record-~a.bin" tag)))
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
                (>= n 60))
      (sleep 0.05)
      (loop (add1 n))))
  (when (eq? 'running (subprocess-status proc))
    (subprocess-kill proc #t))
  (subprocess-wait proc)
  (sync/timeout 5 (semaphore-peek-evt done))
  (unbox out-box))

(define (check-program src value [tag "run"])
  (define output (run-qemu (compile-scheme-image src (scheme-tag-fixnum value))
                           tag))
  (check-regexp-match #rx"AOK" output))

(define (check-trap src [tag "trap"])
  (define output (run-qemu (compile-scheme-image src #f) tag))
  (check-regexp-match #rx"TRAP" output))

;; ---------------------------------------------------------------------------
;; deterministic type-code allocation across provider-first module order

(define codes-src
  "(module a scheme
     (define-struct p (x))
     (define-struct q (y z)))
   (module b scheme
     (define-struct r (v))
     (define (main) 42))")

(define-values (codes-a codes-d) (analyze-multi codes-src 'b))
(check-equal? (diag-msgs codes-d) '())
(define a-types (scheme-declarations-types (module-decls codes-a 'a)))
(define b-types (scheme-declarations-types (module-decls codes-a 'b)))
(check-equal? (map scheme-record-decl-name a-types) '(p q))
(check-equal? (map scheme-record-decl-type-code a-types) '(32 33))
(check-equal? (map scheme-record-decl-fields a-types) '((x) (y z)))
(check-equal? (map scheme-record-decl-name b-types) '(r))
(check-equal? (map scheme-record-decl-type-code b-types) '(34))
(check-equal? (map scheme-record-decl-fields b-types) '((v)))

;; generated value functions are declared in deterministic order
(define a-funs (scheme-declarations-funs (module-decls codes-a 'a)))
(check-equal? (map scheme-fun-decl-name a-funs)
              '(p p? p-x q q? q-y q-z))
(check-equal? (map scheme-fun-decl-arity a-funs)
              '(1 1 1 2 1 1 1))

;; duplicate field names are rejected
(define-values (dup-a dup-d)
  (analyze-multi
   "(module m scheme
      (define-struct bad (x x))
      (define (main) 0))"
   'm))
(check-false dup-a)
(check-true (ormap (lambda (s) (regexp-match? #rx"distinct" s))
                   (diag-msgs dup-d)))

;; explicit value + type provide, struct-out, and type import bindings
(define import-src
  "(module lib scheme
     (define-struct pos (x y))
     (provide pos pos? pos-x pos-y (type pos)))
   (module app scheme
     (require lib)
     (define (main)
       (let ((p (pos 40 2)))
         (+ (pos-x p) (pos-y p)))))")

(define-values (import-a import-d) (analyze-multi import-src 'app))
(check-equal? (diag-msgs import-d) '())
(define app-imports (scheme-declarations-imports (module-decls import-a 'app)))
(check-true (ormap (lambda (i)
                     (and (eq? 'pos (scheme-import-decl-local i))
                          (eq? 'value (scheme-import-decl-space i))))
                   app-imports))
(check-true (ormap (lambda (i)
                     (and (eq? 'pos (scheme-import-decl-local i))
                          (eq? 'type (scheme-import-decl-space i))
                          (eq? 'type (scheme-import-decl-kind i))))
                   app-imports))
(define lib-exports (scheme-declarations-exports (module-decls import-a 'lib)))
(check-true (ormap (lambda (e)
                     (and (eq? 'pos (scheme-export-decl-name e))
                          (eq? 'type (scheme-export-decl-space e))))
                   lib-exports))

;; struct-out provides type + constructor/predicate/accessors
(define struct-out-src
  "(module lib scheme
     (define-struct pos (x y))
     (provide (struct-out pos)))
   (module app scheme
     (require lib)
     (define (main)
       (let ((p (pos 40 2)))
         (+ (pos-x p) (pos-y p)))))")
(define-values (so-a so-d) (analyze-multi struct-out-src 'app))
(check-equal? (diag-msgs so-d) '())
(define so-lib-exports
  (scheme-declarations-exports (module-decls so-a 'lib)))
(check-equal? (map (lambda (e)
                     (list (scheme-export-decl-name e)
                           (scheme-export-decl-space e)))
                   so-lib-exports)
              '((pos type) (pos value) (pos? value)
                (pos-x value) (pos-y value)))

;; A module containing both macro definitions and define-struct is still a
;; runtime module (has #%define-struct but no #%define-values).
(define mixed-src
  "(module lib scheme
     (define-syntax ident (syntax-rules () [(_ x) x]))
     (define-struct pos (x))
     (provide (struct-out pos)))
   (module app scheme
     (require lib)
     (define (main) (pos-x (pos 42))))")
(define-values (mixed-a mixed-d) (analyze-multi mixed-src 'app))
(check-equal? (diag-msgs mixed-d) '())
(check-equal? (map car (scheme-program-analysis-modules mixed-a)) '(lib app))

;; ---------------------------------------------------------------------------
;; QEMU execution

;; basic constructor / predicate / accessors / nested record fields
(check-program
 "(module m scheme
    (define-struct pos (x y))
    (define-struct box2 (a b))
    (define (main)
      (let ((p (pos 40 2))
            (q (box2 (pos 20 1) (pos 20 1))))
        (if (pos? p)
            (if (pos? (box2-a q))
                (+ (pos-x p) (pos-y p))
                0)
            0))))"
 42 "basic")

;; different struct types have distinct type codes for predicates/accessors
(check-program
 "(module m scheme
    (define-struct a (x))
    (define-struct b (x))
    (define (main)
      (let ((p (a 40))
            (q (b 2)))
        (if (a? p)
            (if (a? q)
                0
                (+ (a-x p) (b-x q)))
            0))))"
 42 "distinct")

;; explicit provide + require of value and type spaces
(check-program
 import-src 42 "explicit")

;; struct-out across modules
(check-program struct-out-src 42 "struct-out")

;; records survive moving GC: fields (vector/string/bytes/record) relocate
(check-program
 "(module m scheme
    (define-struct pair2 (a b))
    (define (churn n)
      (if (zero? n)
          0
          (begin
            (pair2 (make-vector 1 1) (make-vector 1 2))
            (make-string 4 #\\a)
            (make-bytes 8 3)
            (churn (- n 1)))))
    (define (main)
      (let ((r (pair2 (make-vector 1 40) (make-vector 1 2))))
        (begin
          (churn 150)
          (if (pair2? r)
              (+ (vector-ref (pair2-a r) 0)
                 (vector-ref (pair2-b r) 0))
              0)))))"
 42 "gc")

;; wrong-type accessor traps
(check-trap
 "(module m scheme
    (define-struct a (x))
    (define-struct b (x))
    (define (main) (a-x (b 1))))"
 "wrong-type")

(printf "tests/scheme/record-qemu: ok\n")
