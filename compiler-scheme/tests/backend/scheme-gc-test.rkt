#lang racket/base

;; S3 scheme precise semispace GC tests.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/vector
         "../qemu-support.rkt"
         "../../abi/api.rkt"
         "../../backend/rv64/target.rkt"
         (prefix-in asm: "../../backend/rv64/asm.rkt")
         (prefix-in lir: "../../backend/scheme/lir.rkt")
         (prefix-in ana: "../../backend/scheme/analyzer.rkt")
         (prefix-in core: "../../backend/scheme/lower.rkt")
         (prefix-in ll: "../../backend/scheme/lower-lir.rkt")
         (prefix-in lv: "../../backend/scheme/liveness.rkt")
         (prefix-in pf: "../../backend/scheme/pre-frame.rkt")
         (prefix-in opt: "../../backend/scheme/optimize.rkt")
         (prefix-in bc: "../../backend/scheme/compile.rkt")
         "../../frontend/reader.rkt"
         "../../../compiler/macro/expand-program.rkt"
         "../../../compiler/macro/model.rkt"
         (only-in "../../lang/scheme/frontend.rkt" parse-scheme-program))

;; semispace A/B layout invariants
(check-equal? rv64-scheme-heap-start rv64-scheme-heap-a-start)
(check-equal? rv64-scheme-heap-end rv64-scheme-heap-b-end)
(check-equal? rv64-scheme-heap-a-end rv64-scheme-heap-b-start)
(check-equal? (- rv64-scheme-heap-a-end rv64-scheme-heap-a-start)
              rv64-scheme-semispace-bytes)
(check-equal? (- rv64-scheme-heap-b-end rv64-scheme-heap-b-start)
              rv64-scheme-semispace-bytes)

;; ---------------------------------------------------------------------------
;; host metadata checks

(define (parse-src src)
  (define mp (expand-program (read-program-string src '<scheme-gc-test>)))
  (parse-scheme-program (macro-program-modules mp) #f))

;; Allocation slow path must keep a dying `init` operand live at the safepoint.
(define dying-init-fn
  (lir:sl-function
   'dying 1 0 4
   (vector
    (lir:sl-block
     'entry
     (vector
      (lir:sl-param (lir:sl-vreg 0) 0)
      (lir:sl-const (lir:sl-vreg 1) (scheme-make-fixnum 7))
      (lir:sl-box-alloc (lir:sl-vreg 2) (lir:sl-vreg 1) 0))
     (lir:sl-ret (lir:sl-vreg 2))))
   abi-code-desc-arity-normal 1))
(define dying-lv (lv:analyze-liveness dying-init-fn))
(define dying-plan (pf:build-scheme-pre-frame-plan dying-init-fn dying-lv))
(define dying-site (hash-ref (pf:scheme-pre-frame-plan-site-map dying-plan) 0))
(check-eq? (pf:sl-site-info-kind dying-site) 'alloc)
;; v1 is not live-out of the alloc (dst v2 is the only later use) but must be
;; present in the safepoint live set because the box init reads it after the GC
;; helper returns.  pre-frame only records the site; L5 derives live slots from
;; the pcode psafepoint barrier.
(define dying-info (lv:liveness-item-info dying-lv 0 2))
(define dying-live-vregs
  (lv:safepoint-live-vregs dying-info
                           (lv:liveness-item-live-out dying-lv 0 2)))
(check-true (and (member 1 dying-live-vregs) #t))
(check-equal? (pf:sl-site-info-save-map dying-site) '())
(check-equal? (pf:sl-site-info-live-slots dying-site) '())

;; Explicit safepoint live-vreg contract (liveness-owned):
;;   call: live-out - defs (dead args are roots? no; live-after values yes)
;;   alloc: (live-out - defs) union uses (slow-stub init sources kept)
(define call-info
  (ana:analyze-sl-instr
   (lir:sl-call (lir:sl-vreg 2) (lir:sl-vreg 0)
                (vector (lir:sl-vreg 0)) 0)))
(check-equal? (lv:safepoint-live-vregs call-info
                                       (lv:bitset-from-ids '(1 2)))
              '(1))
(check-equal? (lv:safepoint-live-vregs call-info
                                       (lv:bitset-from-ids '(0 2)))
              '(0))
(define alloc-info
  (ana:analyze-sl-instr
   (lir:sl-box-alloc (lir:sl-vreg 2) (lir:sl-vreg 1) 0)))
(check-equal? (lv:safepoint-live-vregs alloc-info
                                       (lv:bitset-from-ids '(2)))
              '(1))

;; Emitted program carries GC metadata + a PC label for every safepoint site
;; (call return and alloc slow-stub resume).
(define gc-prog-src
  "(module (app) scheme
     (define (helper x) (+ x 1))
     (define (main) (let ((p (cons 1 2))) (helper (car p))))
     (provide main helper))")
(define gc-opt
  (let* ([core (core:lower-scheme-program (parse-src gc-prog-src))]
         [lir (ll:lower-scheme-lir-program core)])
    (opt:optimize-scheme-program lir)))
(define asm (bc:compile-scheme-program/asm (parse-src gc-prog-src)))
(define defined-labels (asm:asm-program-defined-labels asm))
(define rodata-labels (asm:asm-program-rodata-labels asm))
(define rich-data (asm:asm-program-rich-data asm))
(check-true (and (member 'sc_gc_alloc_raw defined-labels) #t))
(check-true (and (member 'sc_trap_heap_corrupt defined-labels) #t))
(check-true (and (member 'sc_trap_invalid_tag defined-labels) #t))
;; v2 GC hot path has no PC-keyed code table/code-map.
(check-false (and (member (list 'sc_code_table) rodata-labels) #t))
(check-false
 (for/or ([item (in-list rich-data)])
   (and (pair? item) (eq? (car item) 'label)
        (equal? (cdr item) '(sc_code_table)))))
(check-true (and (member (list 'type_desc_table) rodata-labels) #t))

(define (rich-after-label lbl)
  (let loop ([xs rich-data])
    (cond
      [(null? xs) #f]
      [(and (pair? (car xs)) (eq? (car (car xs)) 'label)
            (equal? (cdr (car xs)) lbl))
       (cdr xs)]
      [else (loop (cdr xs))])))

(define (b64-run xs)
  (for/list ([x (in-list xs)]
             #:break (not (and (pair? x) (eq? (car x) 'b64))))
    (cadr x)))

(for ([lfn (in-vector (lir:sl-program-functions gc-opt))])
  (define plan
    (pf:build-scheme-pre-frame-plan lfn (lv:analyze-liveness lfn)))
  (define fid (lir:sl-function-id lfn))
  (define nparams (lir:sl-function-nparams lfn))
  ;; code-desc: 8 words, calling-convention fields only, no frame_layout ptr
  (define cd-label (list 'code_desc fid))
  (check-true (and (member cd-label rodata-labels) #t))
  (define cd-words (b64-run (rich-after-label cd-label)))
  (check-equal? (length cd-words) 8)
  (define frame-size (list-ref cd-words 1))
  (check-true (>= frame-size 24))
  (check-equal? (modulo frame-size 16) 0)
  (check-equal? (list-ref cd-words 2) nparams)
  (check-equal? (list-ref cd-words 3) (list 'param_slots fid))
  (check-equal? (list-ref cd-words 4) (lir:sl-function-arity-flags lfn))
  (check-equal? (list-ref cd-words 5) (lir:sl-function-min-nparams lfn))
  (check-equal? (list-ref cd-words 7) 0)
  ;; no frame_layout metadata is emitted anymore
  (check-false (and (member (list 'frame_layout fid) rodata-labels) #t))
  ;; each safepoint has a code resume label, live_mask and O(1) gc_info
  (define seen-slot-count #f)
  (for ([(site info) (in-hash (pf:scheme-pre-frame-plan-site-map plan))])
    (define site-label (pf:sl-site-info-label info))
    (check-true (and (member site-label defined-labels) #t))
    (define lm-label (list 'live_mask fid site))
    (define gi-label (list 'gc_info fid site))
    (check-true (and (member lm-label rodata-labels) #t))
    (check-true (and (member gi-label rodata-labels) #t))
    (define gi-words (b64-run (rich-after-label gi-label)))
    (check-equal? (length gi-words) 6)
    (define slot-count (list-ref gi-words 1))
    (if seen-slot-count
        (check-equal? slot-count seen-slot-count)
        (begin
          (set! seen-slot-count slot-count)
          (check-equal? frame-size (abi-scheme-frame-size-for-slots slot-count))))
    (define lm-words (b64-run (rich-after-label lm-label)))
    (check-equal? (length lm-words)
                  (max 1 (quotient (+ slot-count 63) 64)))
    (check-equal? (list-ref gi-words 0) lm-label)
    (check-equal? (list-ref gi-words 2)
                  (case (pf:sl-site-info-kind info)
                    [(call) abi-gc-info-site-kind-call-return]
                    [(alloc) abi-gc-info-site-kind-alloc-slow-resume]
                    [(capture) abi-gc-info-site-kind-continuation-capture]
                    [(prompt) abi-gc-info-site-kind-call-return]
                    [else 0]))
    (check-equal? (list-ref gi-words 3) (list site-label))
    (check-equal? (list-ref gi-words 4) nparams) ; +32 aux_slot_base
    (check-equal? (list-ref gi-words 5) 0)))
;; type-desc is 7 words (56B) without version fields; explicit kinds present
(for ([td (in-list '(pair closure box continuation stack-snapshot))])
  (define td-words (b64-run (rich-after-label (list 'type_desc td))))
  (check-equal? (length td-words) 7)
  (check-equal? (list-ref td-words 5) 0)
  (check-equal? (list-ref td-words 6) 0))
(check-equal? (list-ref (b64-run (rich-after-label '(type_desc continuation))) 1)
              abi-type-desc-kind-continuation)
(check-equal? (list-ref (b64-run (rich-after-label '(type_desc stack-snapshot))) 1)
              abi-type-desc-kind-stack-snapshot)
;; constants/extra/runtime roots data root tables exist
(define data-labels (asm:asm-program-data-labels asm))
(for ([l (in-list '((sc_globals_start) (sc_globals_end)
                    (sc_constants_start) (sc_constants_end)
                    (sc_extra_roots_start) (sc_extra_roots_end)
                    (sc_runtime_roots_start) (sc_runtime_roots_end)))])
  (check-true (and (member l data-labels) #t)))
(define bss-labels (asm:asm-program-bss-labels asm))
(check-true (and (member (list 'sc_context) bss-labels) #t))

(require-qemu! "tests/backend/scheme-gc")

(define (check-gc name src semispace expected)
  (check-scheme-exit name src expected #:semispace semispace))

;; garbage allocation triggers repeated collections, result preserved
(check-gc "gc garbage allocation"
          (string-append
           "(module (app) scheme
              " burn-def "
              (define (main) (burn 5000) 42)
              (provide main))")
          16384 42)

;; surviving pair chain updated across many GCs
(check-gc "gc pair list survival"
          (string-append
           "(module (app) scheme
              " burn-def "
              (define (build n acc)
                (if (= n 0) acc (build (- n 1) (cons n acc))))
              (define (sum xs acc)
                (if (null? xs) acc (sum (cdr xs) (+ acc (car xs)))))
              (define (main)
                (let ((xs (build 100 (quote ()))))
                  (begin (burn 5000)
                         (if (= (sum xs 0) 5050) 42 0))))
              (provide main))")
          16384 42)

;; closure + boxed mutable capture live across GC
(check-gc "gc closure/box survival"
          (string-append
           "(module (app) scheme
              " burn-def "
              (define (main)
                (let ((x 0))
                  (let ((inc (lambda () (set! x (+ x 1))))
                        (get (lambda () x)))
                    (begin (burn 5000) (inc) (burn 5000) (inc)
                           (if (= (get) 2) 42 0)))))
              (provide main))")
          16384 42)

;; closure free variable points to pair moved by GC
(check-gc "gc closure free pair"
          (string-append
           "(module (app) scheme
              " burn-def "
              (define (make-holder p) (lambda () (car p)))
              (define (main)
                (let ((h (make-holder (cons 42 0))))
                  (begin (burn 5000)
                         (if (= (h) 42) 42 0))))
              (provide main))")
          16384 42)

;; globals from a required module are GC roots
(check-gc "gc module global roots"
          (string-append
           "(module (base) scheme
              (define g (cons 10 32))
              (define (get) g)
              (provide g get))
            (module (app) scheme
              (require (base))
              " burn-def "
              (define (main)
                (begin (burn 5000)
                       (if (= (+ (car g) (cdr g)) 42)
                           (if (= (car (get)) 10) 42 0)
                           0)))
              (provide main))")
          16384 42)

;; deep non-tail recursion across stack segments + GC at the bottom
(check-gc "gc segmented stack roots"
          (string-append
           "(module (app) scheme
              " burn-def "
              (define (deep n)
                (if (= n 0)
                    (begin (burn 3000) 42)
                    (+ 0 (deep (- n 1)))))
              (define (main) (deep 6000))
              (provide main))")
          8192 42)

;; high register pressure + live pair arguments across alloc slow path
(check-gc "gc pressure live pairs"
          (string-append
           "(module (app) scheme
              (define (check a b c d e f g h i j k l m n o p q r s t)
                (let ((z (cons (car a) (car t))))
                  (if (= (car z) 1)
                      (if (= (car b) 1)
                          (if (= (car m) 1)
                              (if (= (car t) 1) 42 0)
                              0)
                          0)
                      0)))
              (define (loop n)
                (if (= n 0) 42
                    (if (= (check (cons 1 0) (cons 1 0) (cons 1 0) (cons 1 0)
                                  (cons 1 0) (cons 1 0) (cons 1 0) (cons 1 0)
                                  (cons 1 0) (cons 1 0) (cons 1 0) (cons 1 0)
                                  (cons 1 0) (cons 1 0) (cons 1 0) (cons 1 0)
                                  (cons 1 0) (cons 1 0) (cons 1 0) (cons 1 0)) 42)
                        (loop (- n 1))
                        0)))
              (define (main) (loop 1000))
              (provide main))")
          16384 42)

;; negative: live data larger than the semispace hits alloc-exhausted exit 16
(check-gc "gc alloc exhausted fatal"
          "(module (app) scheme
             (define (build n acc)
               (if (= n 0) acc (build (- n 1) (cons n acc))))
             (define (main) (build 100 (quote ())))
             (provide main))"
          512 16)

(run-scheme-batch! "tests/backend/scheme-gc")

(printf "tests/backend/scheme-gc: ok\n")
