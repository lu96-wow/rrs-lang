#lang racket/base

;; Scheme stack-snapshot capture/resume + snapshot GC scanning tests.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         "../qemu-support.rkt"
         "../../abi/api.rkt"
         (prefix-in pf: "../../backend/scheme/pre-frame.rkt")
         "../../backend/scheme/compile.rkt"
         "../../backend/rv64/target.rkt"
         "../../srt/compile.rkt"
         "../../frontend/reader.rkt"
         (prefix-in asm: "../../backend/rv64/asm.rkt")
         (prefix-in lir: "../../backend/scheme/lir.rkt")
         (prefix-in core: "../../backend/scheme/lower.rkt")
         (prefix-in ll: "../../backend/scheme/lower-lir.rkt")
         (prefix-in lv: "../../backend/scheme/liveness.rkt")
         (prefix-in opt: "../../backend/scheme/optimize.rkt")
         "../../../compiler/macro/expand-program.rkt"
         "../../../compiler/macro/model.rkt"
         (only-in "../../lang/scheme/frontend.rkt" parse-scheme-program))

(define (parse-src src)
  (define mp (expand-program (read-program-string src '<scheme-cont-test>)))
  (parse-scheme-program (macro-program-modules mp) #f))

(define capture-src
  "(module (app) scheme
     (define p (cons 1 2))
     (define (main)
       (let ((v (%capture-continuation)))
         (if (pair? p) v p)))
     (provide main p))")

;; Capture produces a safepoint site of kind capture with normal live slots.
(define capture-opt
  (let* ([core (core:lower-scheme-program (parse-src capture-src))]
         [lir (ll:lower-scheme-lir-program core)])
    (opt:optimize-scheme-program lir)))
(define capture-plans
  (for/hash ([fn (in-vector (lir:sl-program-functions capture-opt))])
    (values (lir:sl-function-id fn)
            (pf:build-scheme-pre-frame-plan fn (lv:analyze-liveness fn)))))
(define found-capture?
  (for*/or ([plan (in-hash-values capture-plans)]
            [(site info) (in-hash (pf:scheme-pre-frame-plan-site-map plan))])
    (eq? (pf:sl-site-info-kind info) 'capture)))
(check-true (and found-capture? #t))

;; Emitted image links both new runtime helpers and the raw scratch area.
(define asm (compile-scheme-program/asm (parse-src capture-src)))
(define defined (asm:asm-program-defined-labels asm))
(for ([name (in-list '(sc_stack_capture sc_stack_restore sc_stack_abort
                       sc_stack_apply))])
  (check-true (and (member name defined) #t)))
(define bundle (load-srt-bundle))
(define helpers (srt-bundle-helpers bundle))
(for ([name (in-list '(sc_gc_alloc_raw sc_stack_capture sc_stack_restore
                       sc_stack_abort sc_stack_apply))])
  (check-true (hash-has-key? helpers name)))
(check-equal? (vector-length (srt-helper-param-offsets
                              (hash-ref helpers 'sc_stack_capture)))
              9)
(check-equal? (vector-length (srt-helper-param-offsets
                              (hash-ref helpers 'sc_stack_restore)))
              8)
(check-equal? (vector-length (srt-helper-param-offsets
                              (hash-ref helpers 'sc_stack_abort)))
              6)
(check-equal? (vector-length (srt-helper-param-offsets
                              (hash-ref helpers 'sc_stack_apply)))
              13)
(define bss-labels (asm:asm-program-bss-labels asm))
(check-true (and (member '(sc_runtime scratch) bss-labels) #t))

(require-qemu! "tests/backend/scheme-continuation")

;; Build a program with a capture point that saves the continuation on first
;; entry and returns (+ delivered-value (car p)) on resumed entry.
(define (capture-program main-expr [extra-defs ""])
  (string-append
   "(module (app) scheme\n"
   burn-def "\n"
   "(define k #f)\n"
   "(define first #t)\n"
   "(define (capture-point p)\n"
   "  (let ((v (%capture-continuation)))\n"
   "    (if first\n"
   "        (begin (set! first #f) (set! k v) 0)\n"
   "        (+ v (car p)))))\n"
   extra-defs "\n"
   "(define (main) " main-expr ")\n"
   "(provide main))"))

;; simple capture + immediate resume returns delivered value from capture site
(check-scheme-exit
 "continuation simple capture/resume"
 "(module (app) scheme
    (define (main)
      (let ((v (%capture-continuation)))
        (if (eq? v 42) v (%resume-continuation v 42))))
    (provide main))"
 42)

;; captured live pair is updated in the snapshot by GC before resume
(check-scheme-exit
 "continuation snapshot GC updates frame slots"
 (capture-program
  "(let ((r (capture-point (cons 40 2))))
     (if (= r 0)
         (begin (burn 5000) (%resume-continuation k 2))
         r))")
 42 #:semispace 16384)

;; the same continuation snapshot is resumed twice; each resume gets an
;; independent active stack and survives GC between resumes
(check-scheme-exit
 "continuation multi-shot resume under GC"
 (capture-program
  "(let ((r (capture-point (cons 40 2))))
     (if (= r 0)
         (begin (burn 5000) (%resume-continuation k 2))
         (if (= r 42)
             (begin (burn 5000) (%resume-continuation k 100))
             r)))")
 140 #:semispace 16384)

;; capture/resume across multiple active stack segments
(check-scheme-exit
 "continuation cross-segment snapshot"
 (capture-program
  "(let ((r (deep 2000 (cons 40 2))))
     (if (= r 0)
         (begin (burn 3000) (%resume-continuation k 2))
         r))"
  "(define (deep n p)
     (if (= n 0)
         (capture-point p)
         (+ 0 (deep (- n 1) p))))")
 42 #:semispace 1048576)

;; unreachable snapshots are reclaimed by GC (small semispace would exhaust
;; immediately if every discarded continuation snapshot stayed live)
(check-scheme-exit
 "continuation unreachable snapshot reclaimed"
 (string-append
  "(module (app) scheme
     " burn-def "
     (define (main)
       (let loop ((n 100) (acc 0))
         (if (= n 0)
             (if (= acc 0) 42 0)
             (begin (%capture-continuation) (loop (- n 1) acc)))))
     (provide main))")
 42 #:semispace 16384)

;; Immediate resume from deep inside the stack must not need old + new stacks
;; in the arena at the same time.  pcall barriers force live parameter values
;; into home slots, so each frame is ~400B; 9000 frames still occupy ~56 of the
;; 64 arena segments and exercise segment reuse without relying on the old
;; smaller pre-barrier frame footprint.
(check-scheme-exit
 "continuation deep immediate resume reuses old segments"
 (string-append
  "(module (app) scheme\n"
  "  (define saved #f)\n"
  "  (define first #t)\n"
  "  (define (deep n a b c d e f g h i j k l m o p q r s t u)\n"
  "    (if (= n 0)\n"
  "        (let ((v (%capture-continuation)))\n"
  "          (if first\n"
  "              (begin (set! first #f) (set! saved v)\n"
  "                     (%resume-continuation v 42))\n"
  "              v))\n"
  "        (+ 0 (deep (- n 1) a b c d e f g h i j k l m o p q r s t u))))\n"
  "  (define (main)\n"
  "    (deep 9000 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1))\n"
  "  (provide main saved))")
 42)

;; The low-level resume primitive must reject non-continuation objects rather
;; than dereferencing arbitrary memory as snapshot fields.
(check-scheme-exit
 "resume non-continuation traps type"
 "(module (app) scheme
    (define (main)
      (begin (%resume-continuation 1 0) 0))
    (provide main))"
 12)

(run-scheme-batch! "tests/backend/scheme-continuation")

(printf "tests/backend/scheme-continuation: ok\n")
