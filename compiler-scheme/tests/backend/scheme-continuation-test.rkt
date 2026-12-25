#lang racket/base

;; Scheme stack-snapshot capture/resume + snapshot GC scanning tests.
;;
;; Host checks cover the new LIR capture safepoint kind and srt helper metadata;
;; QEMU vertical tests cover simple capture/resume, multi-shot resume under GC
;; pressure, cross-segment snapshots, and reclamation of unreachable snapshots.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/vector
         "../../driver.rkt"
         "../../abi/api.rkt"
         "../../backend/scheme/emit.rkt"
         "../../backend/scheme/compile.rkt"
         "../../backend/rv64/target.rkt"
         "../../srt/compile.rkt"
         "../../frontend/reader.rkt"
         (prefix-in asm: "../../backend/rv64/asm.rkt")
         (prefix-in lir: "../../backend/scheme/lir.rkt")
         (prefix-in core: "../../backend/scheme/lower.rkt")
         (prefix-in ll: "../../backend/scheme/lower-lir.rkt")
         (prefix-in lv: "../../backend/scheme/liveness.rkt")
         (prefix-in ra: "../../backend/scheme/regalloc.rkt")
         (prefix-in as: "../../backend/scheme/assign.rkt")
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
(define located
  (let* ([core (core:lower-scheme-program (parse-src capture-src))]
         [lir (ll:lower-scheme-lir-program core)]
         [opt (opt:optimize-scheme-program lir)]
         [lvs (for/hash ([fn (in-vector (lir:sl-program-functions opt))])
                (values (lir:sl-function-id fn) (lv:analyze-liveness fn)))]
         [als (for/hash ([fn (in-vector (lir:sl-program-functions opt))])
                (define id (lir:sl-function-id fn))
                (values id (ra:allocate-registers fn (hash-ref lvs id))))])
    (as:assign-program opt lvs als)))
(define found-capture?
  (for*/or ([lf (in-vector (as:located-program-functions located))]
            [(site info) (in-hash (as:located-function-site-map lf))])
    (and (eq? (as:sl-site-info-kind info) 'capture)
         (pair? (as:sl-site-info-live-slots info)))))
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

;; ---------------------------------------------------------------------------
;; QEMU behavior tests

(define qemu (find-executable-path "qemu-system-riscv64"))
(unless qemu
  (printf "tests/backend/scheme-continuation: host ok; qemu skipped\n")
  (exit 0))

(define (exit-code bytes expected who)
  (define tmp (make-temporary-file "lang-scheme-cont-~a.bin"))
  (call-with-output-file tmp #:exists 'replace
    (lambda (o) (write-bytes bytes o)))
  (define-values (proc out in err)
    (subprocess #f #f #f qemu
                "-machine" "virt" "-bios" "none" "-nographic"
                "-monitor" "none" "-serial" "none"
                "-smp" "1" "-m" "128M"
                "-device" (format "loader,file=~a,addr=0x80000000,cpu-num=0" tmp)))
  (close-output-port in)
  (define done (make-semaphore))
  (thread (lambda ()
            (subprocess-wait proc)
            (semaphore-post done)))
  (define finished (sync/timeout 10 (semaphore-peek-evt done)))
  (unless finished
    (subprocess-kill proc #t)
    (subprocess-wait proc))
  (close-input-port out)
  (close-input-port err)
  (define status (if finished (subprocess-status proc) 'timeout))
  (delete-file tmp)
  (check-equal? status expected who)
  (void))

(define (check-cont name src expected #:semispace [ss #f])
  (define img
    (if ss
        (parameterize ([current-scheme-semispace-bytes ss])
          (compile-scheme-source src))
        (compile-scheme-source src)))
  (exit-code img expected name))

(define burn-def
  "(define (burn n)
     (if (= n 0) 0 (begin (cons n n) (burn (- n 1)))))")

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
(check-cont
 "continuation simple capture/resume"
 "(module (app) scheme
    (define (main)
      (let ((v (%capture-continuation)))
        (if (eq? v 42) v (%resume-continuation v 42))))
    (provide main))"
 42)

;; captured live pair is updated in the snapshot by GC before resume
(check-cont
 "continuation snapshot GC updates frame slots"
 (capture-program
  "(let ((r (capture-point (cons 40 2))))
     (if (= r 0)
         (begin (burn 5000) (%resume-continuation k 2))
         r))")
 42 #:semispace 16384)

;; the same continuation snapshot is resumed twice; each resume gets an
;; independent active stack and survives GC between resumes
(check-cont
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
(check-cont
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
(check-cont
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
;; in the arena at the same time.  With ~35 segments live, the old ordering
;; (allocate restored segments before recycling the old chain, plus an arena
;; copy of the boot snapshot) exceeded the 64-segment arena.
(check-cont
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
  "    (deep 11000 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1))\n"
  "  (provide main saved))")
 42)

;; The low-level resume primitive must reject non-continuation objects rather
;; than dereferencing arbitrary memory as snapshot fields.
(check-cont
 "resume non-continuation traps type"
 "(module (app) scheme
    (define (main)
      (begin (%resume-continuation 1 0) 0))
    (provide main))"
 12)

(printf "tests/backend/scheme-continuation: ok\n")
