#lang racket/base

;; S4.2 frame-indexed continuation marks + hidden frame mark_map/frame_id slots.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         "../../driver.rkt"
         "../../abi/api.rkt"
         "../../backend/scheme/emit.rkt"
         "../../backend/scheme/compile.rkt"
         "../../backend/scheme/lir.rkt"
         "../../backend/scheme/lower.rkt"
         "../../backend/scheme/lower-lir.rkt"
         "../../backend/scheme/liveness.rkt"
         "../../backend/scheme/regalloc.rkt"
         "../../backend/scheme/assign.rkt"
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
(define located
  (let* ([core (lower-scheme-program prog)]
         [lir (lower-scheme-lir-program core)]
         [opt (optimize-scheme-program lir)]
         [lvs (for/hash ([fn (in-vector (sl-program-functions opt))])
                 (values (sl-function-id fn) (analyze-liveness fn)))]
         [als (for/hash ([fn (in-vector (sl-program-functions opt))])
                 (define id (sl-function-id fn))
                 (values id (allocate-registers fn (hash-ref lvs id))))])
    (assign-program opt lvs als)))
(for ([lf (in-vector (located-program-functions located))])
  (define nparams (located-function-nparams lf))
  (define slot-count (located-function-slot-count lf))
  (check-true (>= slot-count (+ nparams abi-frame-aux-slot-count)))
  (for ([(site info) (in-hash (located-function-site-map lf))])
    (check-true
     (and (member (+ nparams abi-frame-mark-slot-delta)
                  (sl-site-info-live-slots info))
          #t)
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
(define barrier-located
  (let* ([core (lower-scheme-program barrier-prog)]
         [lir (lower-scheme-lir-program core)]
         [opt (optimize-scheme-program lir)]
         [lvs (for/hash ([fn (in-vector (sl-program-functions opt))])
                 (values (sl-function-id fn) (analyze-liveness fn)))]
         [als (for/hash ([fn (in-vector (sl-program-functions opt))])
                 (define id (sl-function-id fn))
                 (values id (allocate-registers fn (hash-ref lvs id))))])
    (assign-program opt lvs als)))
(for ([lf (in-vector (located-program-functions barrier-located))])
  (for ([(site info) (in-hash (located-function-site-map lf))])
    (when (eq? (sl-site-info-kind info) 'prompt)
      (define fid (sl-function-id (located-function-function lf)))
      (define rich (asm:asm-program-rich-data
                    (compile-scheme-program/asm barrier-prog)))
      (define info-label (list 'prompt_barrier_info fid site))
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

;; ---------------------------------------------------------------------------
;; QEMU behavior

(define qemu (find-executable-path "qemu-system-riscv64"))
(unless qemu
  (printf "tests/backend/scheme-marks: host ok; qemu skipped\n")
  (exit 0))

(define (exit-code bytes expected who)
  (define tmp (make-temporary-file "lang-scheme-marks-~a.bin"))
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

(define (check-q name src expected #:semispace [ss #f])
  (define img
    (if ss
        (parameterize ([current-scheme-semispace-bytes ss])
          (compile-scheme-source src))
        (compile-scheme-source src)))
  (exit-code img expected name))

(check-q
 "mark visible in current frame"
 "(module (app) scheme
    (define (main)
      (if (= (with-continuation-mark 1 42 (%current-mark-set-first 1 0)) 42)
          42 0))
    (provide main))"
 42)

(check-q
 "missing mark returns supplied none value"
 "(module (app) scheme
    (define (main)
      (if (= (%current-mark-set-first 1 99) 99) 42 0))
    (provide main))"
 42)

(check-q
 "mark visible in callee frame"
 "(module (app) scheme
    (define (peek) (%current-mark-set-first 1 0))
    (define (main)
      (with-continuation-mark 1 42 (peek)))
    (provide main peek))"
 42)

(check-q
 "tail nested same key replaces mark"
 "(module (app) scheme
    (define (main)
      (with-continuation-mark 1 10
        (with-continuation-mark 1 42
          (%current-mark-set-first 1 0))))
    (provide main))"
 42)

(check-q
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

(check-q
 "mark survives tail calls through a loop"
 "(module (app) scheme
    (define (ping n)
      (if (= n 0) (%current-mark-set-first 1 0) (ping (- n 1))))
    (define (main)
      (with-continuation-mark 1 42 (ping 50)))
    (provide main ping))"
 42)

(check-q
 "frame_id preserved across tail call"
 "(module (app) scheme
    (define (tail-check id)
      (if (eq? (%get-current-frame-id) id) 42 0))
    (define (main)
      (tail-check (%get-current-frame-id)))
    (provide main tail-check))"
 42)

(check-q
 "fresh frame_id on non-tail call"
 "(module (app) scheme
    (define (fresh-check id)
      (if (eq? (%get-current-frame-id) id) 0 1))
    (define (main)
      (if (= (fresh-check (%get-current-frame-id)) 1) 42 0))
    (provide main fresh-check))"
 42)

(define burn-def
  "(define (burn n)
     (if (= n 0) 0 (begin (cons n n) (burn (- n 1)))))")

(check-q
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

(check-q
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

(check-q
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

(printf "tests/backend/scheme-marks: ok\n")
