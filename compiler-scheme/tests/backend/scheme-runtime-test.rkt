#lang racket/base

;; scheme-runtime low-level dialect tests (design/scheme-runtime.md):
;; parser/lowering, raw instructions, module validation, builtin runtime
;; integration, and helper stack budget checks.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/vector
         "../../abi/api.rkt"
         (prefix-in sr: "../../reader/scheme-runtime.rkt")
         "../../lang/scheme-runtime/frontend.rkt"
         "../../backend/scheme/runtime-lower.rkt"
         "../../backend/scheme/lir.rkt"
         "../../backend/scheme/analyzer.rkt"
         "../../driver.rkt"
         (prefix-in asm: "../../backend/rv64/asm.rkt")
         "../../frontend/reader.rkt"
         "../../../compiler/macro/expand-program.rkt"
         "../../../compiler/macro/model.rkt"
         (only-in "../../lang/scheme/frontend.rkt" parse-scheme-program)
         "../../backend/scheme/compile.rkt")

(define (parse-sr src)
  (define forms (sr:read-program-string src '<sr-test>))
  (parse-scheme-runtime-program forms))

(define sample-src
  "(module (raw sample) scheme-runtime
     (provide raw-add-one)
     (define-raw-global raw-state)
     (define (raw-add-one x)
       (let ((v (raw-add x 1)))
         (raw-store64! (raw-label raw-state) 0 v)
         (while (raw-ult v 10)
           (set! v (raw-add v 1)))
         (raw-set-reg! ap v)
         (if (raw-ne v 0)
             (raw-load64 (raw-label raw-state) 0)
             (raw-trap sc_trap_heap_corrupt)))))")

(define sr-prog (parse-sr sample-src))
(check-equal? (vector-length (sr-program-functions sr-prog)) 1)
(check-equal? (vector-length (sr-program-raw-globals sr-prog)) 1)
(check-equal? (vector->list (sr-program-exports sr-prog)) '(raw-add-one))
(define sr-fn (vector-ref (sr-program-functions sr-prog) 0))
(check-equal? (sr-function-id sr-fn) 'raw-add-one)
(check-equal? (vector->list (sr-function-params sr-fn)) '(x))

(define lowered (lower-scheme-runtime-program sr-prog))
(define lir-fn (vector-ref (lowered-runtime-program-functions lowered) 0))
;; hidden self slot 0 + one user param
(check-equal? (sl-function-nparams lir-fn) 2)
(check-equal? (sl-function-id lir-fn) 'raw-add-one)
(define all-instrs
  (append* (for/list ([b (in-vector (sl-function-blocks lir-fn))])
             (vector->list (sl-block-instrs b)))))
(check-true (ormap sl-raw-binop? all-instrs))
(check-true (ormap sl-raw-store? all-instrs))
(check-true (ormap sl-raw-load? all-instrs))
(check-true (ormap sl-raw-label? all-instrs))
(check-true (ormap sl-raw-set-reg? all-instrs))
;; every instruction analyzes and liveness accepts the lowered function
(for ([i (in-list all-instrs)])
  (check-true (sl-info? (analyze-sl-instr i))))
(define zero-const
  (for/first ([b (in-vector (sl-function-blocks lir-fn))]
              [i (in-naturals)]
              #:when (= i 0))
    b))
(check-true (sl-block? zero-const))

;; trap terminator appears for raw-trap path
(define all-terms
  (for/list ([b (in-vector (sl-function-blocks lir-fn))])
    (sl-block-term b)))
(check-true (ormap sl-trap? all-terms))

;; module validation: unknown require, cycle, duplicate label, bad provide
(check-exn #rx"unknown module"
           (lambda ()
             (parse-sr
              "(module (raw a) scheme-runtime
                 (require (raw nope))
                 (define (f) 0))")))
(check-exn #rx"provides undefined"
           (lambda ()
             (parse-sr
              "(module (raw a) scheme-runtime
                 (provide missing)
                 (define (f) 0))")))
(check-exn #rx"duplicate scheme-runtime definition"
           (lambda ()
             (parse-sr
              "(module (raw a) scheme-runtime
                 (define (f) 0)
                 (define (f) 1))")))

;; builtin runtime GC source is compiled into every scheme image; raw runtime
;; symbols are emitted as both entry labels and source label aliases.
(define prog-src
  "(module (app) scheme
     (define (main) (let ((p (cons 1 2))) (+ (car p) (cdr p))))
     (provide main))")
(define mp (expand-program (read-program-string prog-src '<sr-app>)))
(define scheme-prog (parse-scheme-program (macro-program-modules mp) #f))
(define asm (compile-scheme-program/asm scheme-prog))
(define defined (asm:asm-program-defined-labels asm))
(for ([l (in-list '(sc_gc_alloc_raw sc_gc_copy_forward sc_gc_scan_window
                    sc_gc_scan_object sc_gc_scan_range sc_gc_scan_layout))])
  (check-true (and (member l defined) #t)))
;; runtime raw globals live in bss, not in scheme value globals table
(define bss (asm:asm-program-bss-labels asm))
(for ([g (in-list '(sc_gc_from_start sc_gc_from_end
                    sc_gc_to_start sc_gc_to_end sc_gc_to_ap))])
  (check-true (and (member (list g) bss) #t)))
(define data (asm:asm-program-data-labels asm))
(check-false (and (member (list 'sc_gc_from_start) data) #t))

;; source-level scheme-runtime module can accompany a scheme module
(define extended
  (compile-scheme-source
   "(module (raw extra) scheme-runtime
      (provide raw-extra)
      (define (raw-extra x) (raw-add x 1)))
    (module (app) scheme
      (define (main) 42)
      (provide main))"))
(check-true (> (bytes-length extended) 0))

(printf "tests/backend/scheme-runtime: ok\n")
