#lang racket/base

;; S4.2 frame-indexed continuation marks + hidden frame mark_map/frame_id slots.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         "../qemu-support.rkt"
         "../../abi/api.rkt"
         (prefix-in pf: "../../backend/scheme/pre-frame.rkt")
         "../../backend/scheme/compile.rkt"
         "../../backend/scheme/lir.rkt"
         "../../backend/scheme/lower.rkt"
         "../../backend/scheme/lower-lir.rkt"
         "../../backend/scheme/liveness.rkt"
         "../../backend/scheme/optimize.rkt"
         "../../frontend/reader.rkt"
         "../../../compiler/macro/expand-program.rkt"
         "../../../compiler/macro/model.rkt"
         (prefix-in asm: "../../backend/rv64/asm.rkt")
         (only-in "../../lang/scheme/frontend.rkt" parse-scheme-program))

(define (parse-src src)
  (define mp (expand-program (read-program-string src '<scheme-marks-test>)))
  (parse-scheme-program (macro-program-modules mp) #f))

;; Host invariant: every safepoint site live-mask includes the hidden mark_map
;; slot at index nparams, and gc_info+32 records aux_slot_base = nparams.
(define prog
  (parse-src
   "(module (app) scheme
      (define (main)
        (with-continuation-mark 1 42 (%current-mark-set-first 1 0)))
      (provide main))"))
(define (opt-lir-src src)
  (let* ([core (lower-scheme-program (parse-src src))]
         [lir (lower-scheme-lir-program core)])
    (optimize-scheme-program lir)))

(define prog-opt (opt-lir-src
                  "(module (app) scheme
                     (define (main)
                       (with-continuation-mark 1 42 (%current-mark-set-first 1 0)))
                     (provide main))"))
(define prog-plans
  (for/hash ([fn (in-vector (sl-program-functions prog-opt))])
    (values (sl-function-id fn)
            (pf:build-scheme-pre-frame-plan fn (analyze-liveness fn)))))
(define marks-asm (compile-scheme-program/asm prog))
(define marks-rich (asm:asm-program-rich-data marks-asm))
(define (marks-after-label lbl)
  (let loop ([xs marks-rich])
    (cond
      [(null? xs) #f]
      [(and (pair? (car xs)) (eq? (car (car xs)) 'label)
            (equal? (cdr (car xs)) lbl))
       (cdr xs)]
      [else (loop (cdr xs))])))
(define (marks-b64-run xs)
  (for/list ([x (in-list xs)]
             #:break (not (and (pair? x) (eq? (car x) 'b64))))
    (cadr x)))
(for ([(fid plan) (in-hash prog-plans)])
  (define fn (pf:scheme-pre-frame-plan-function plan))
  (define nparams (sl-function-nparams fn))
  (define slot-count (pf:scheme-pre-frame-plan-slot-count plan))
  (check-true (>= slot-count (+ nparams abi-frame-aux-slot-count)))
  (for ([(site info) (in-hash (pf:scheme-pre-frame-plan-site-map plan))])
    ;; Pre-frame only records the site; the final live_mask from L5 must
    ;; include the hidden mark_map slot at index nparams.
    (define mask-words
      (marks-b64-run (marks-after-label (list 'live_mask fid site))))
    (define nparams* (+ nparams abi-frame-mark-slot-delta))
    (define word (quotient nparams* 64))
    (define bit (modulo nparams* 64))
    (check-true (> (length mask-words) word))
    (check-true
     (not (zero? (bitwise-and (list-ref mask-words word)
                              (arithmetic-shift 1 bit))))
     (format "mark slot missing from site ~a live mask" site))))


;; Host invariant: %call-with-prompt emits a prompt-boundary barrier gc_info
;; (slot_count=1, live slot0 prompt) alongside the normal wrapper call site.
(define barrier-prog
  (parse-src
   "(module (app) scheme
      (define (main)
        (call-with-continuation-prompt
          (lambda () 42)
          default-continuation-prompt-tag
          (lambda (v) v)))
      (provide main))"))
(define barrier-opt (opt-lir-src
                     "(module (app) scheme
                        (define (main)
                          (call-with-continuation-prompt
                            (lambda () 42)
                            default-continuation-prompt-tag
                            (lambda (v) v)))
                        (provide main))"))
(define barrier-plans
  (for/hash ([fn (in-vector (sl-program-functions barrier-opt))])
    (values (sl-function-id fn)
            (pf:build-scheme-pre-frame-plan fn (analyze-liveness fn)))))
(for ([(fid plan) (in-hash barrier-plans)])
  (for ([(site info) (in-hash (pf:scheme-pre-frame-plan-site-map plan))])
    (when (eq? (pf:sl-site-info-kind info) 'prompt)
      (define fid* fid)
      (define rich (asm:asm-program-rich-data
                    (compile-scheme-program/asm barrier-prog)))
      (define info-label (list 'prompt_barrier_info fid* site))
      (define hit
        (for/or ([item (in-list rich)])
          (and (pair? item) (eq? (car item) 'label)
               (equal? (cdr item) info-label)
               item)))
      (check-true (and hit #t))
      (define gi-words
        (for/list ([x (in-list (cdr (member hit rich)))]
                   #:break (not (and (pair? x) (eq? (car x) 'b64))))
          (cadr x)))
      (check-equal? (list-ref gi-words 1) 1) ; slot_count (slot0 prompt)
      (check-equal? (list-ref gi-words 2)
                    abi-gc-info-site-kind-prompt-boundary))))

(require-qemu! "tests/backend/scheme-marks")

(check-scheme-exit
 "mark visible in current frame"
 "(module (app) scheme
    (define (main)
      (if (= (with-continuation-mark 1 42 (%current-mark-set-first 1 0)) 42)
          42 0))
    (provide main))"
 42)

(check-scheme-exit
 "missing mark returns supplied none value"
 "(module (app) scheme
    (define (main)
      (if (= (%current-mark-set-first 1 99) 99) 42 0))
    (provide main))"
 42)

(check-scheme-exit
 "mark visible in callee frame"
 "(module (app) scheme
    (define (peek) (%current-mark-set-first 1 0))
    (define (main)
      (with-continuation-mark 1 42 (peek)))
    (provide main peek))"
 42)

(check-scheme-exit
 "tail nested same key replaces mark"
 "(module (app) scheme
    (define (main)
      (with-continuation-mark 1 10
        (with-continuation-mark 1 42
          (%current-mark-set-first 1 0))))
    (provide main))"
 42)

(check-scheme-exit
 "non-tail nested mark does not leak into outer frame"
 "(module (app) scheme
    (define (peek) (%current-mark-set-first 1 0))
    (define (main)
      (with-continuation-mark 1 10
        (if (= (with-continuation-mark 1 42 (peek)) 42)
            (if (= (peek) 10) 42 0)
            0)))
    (provide main peek))"
 42)

(check-scheme-exit
 "mark survives tail calls through a loop"
 "(module (app) scheme
    (define (ping n)
      (if (= n 0) (%current-mark-set-first 1 0) (ping (- n 1))))
    (define (main)
      (with-continuation-mark 1 42 (ping 50)))
    (provide main ping))"
 42)

(check-scheme-exit
 "frame_id preserved across tail call"
 "(module (app) scheme
    (define (tail-check id)
      (if (eq? (%get-current-frame-id) id) 42 0))
    (define (main)
      (tail-check (%get-current-frame-id)))
    (provide main tail-check))"
 42)

(check-scheme-exit
 "fresh frame_id on non-tail call"
 "(module (app) scheme
    (define (fresh-check id)
      (if (eq? (%get-current-frame-id) id) 0 1))
    (define (main)
      (if (= (fresh-check (%get-current-frame-id)) 1) 42 0))
    (provide main fresh-check))"
 42)
(check-scheme-exit
 "captured continuation restores frame mark map across GC"
 (string-append
  "(module (app) scheme\n"
  burn-def "\n"
  "(define first #t)\n"
  "(define k #f)\n"
  "(define (main)\n"
  "  (with-continuation-mark 1 42\n"
  "    (let ((v (%capture-continuation)))\n"
  "      (if first\n"
  "          (begin\n"
  "            (set! first #f)\n"
  "            (set! k v)\n"
  "            (burn 3000)\n"
  "            (with-continuation-mark 1 0\n"
  "              (%resume-continuation v 7)))\n"
  "          (%current-mark-set-first 1 0)))))\n"
  "(provide main))")
 42 #:semispace 16384)

(check-scheme-exit
 "marks inside prompt are visible"
 "(module (app) scheme
    (define (main)
      (call-with-continuation-prompt
        (lambda ()
          (with-continuation-mark 1 42 (%current-mark-set-first 1 0)))
        default-continuation-prompt-tag
        (lambda (v) v)))
    (provide main))"
 42)

(check-scheme-exit
 "mark query stops at prompt barrier"
 "(module (app) scheme
    (define (main)
      (with-continuation-mark 1 10
        (call-with-continuation-prompt
          (lambda ()
            (if (= (%current-mark-set-first 1 0) 0) 42 0))
          default-continuation-prompt-tag
          (lambda (v) v))))
    (provide main))"
 42)

(run-scheme-batch! "tests/backend/scheme-marks")

(printf "tests/backend/scheme-marks: ok\n")
