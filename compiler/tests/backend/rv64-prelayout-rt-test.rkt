#lang racket/base

;; rt backend migration regression tests for the pre-RA layout/relax pipeline.
;;
;; The public rt compile-* paths now emit pcode before register allocation,
;; relax branches with short-lived pvreg scratch operands, allocate homes, and
;; lower with layout preservation.  These tests exercise the new path end to
;; end (QEMU checks are skipped when qemu-system-riscv64 is unavailable).

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/string
         racket/file
         racket/vector
         "../../abi/api.rkt"
         "../../common/api.rkt"
         "../../common/diagnostics.rkt"
         "../../reader/rt.rkt"
         "../../macro/expand-program.rkt"
         "../../macro/model.rkt"
         "../../lang/rt/declarations.rkt"
         "../../lang/rt/declare.rkt"
         "../../lang/rt/parse.rkt"
         "../../lang/rt/check.rkt"
         "../../lang/rt/optimize.rkt"
         "../../lang/rt/storage.rkt"
         "../../lang/rt/lower.rkt"
         "../../backend/rt/ir.rkt"
         "../../backend/rt/verify.rkt"
         "../../backend/rt/optimize.rkt"
         "../../backend/rv64-prelayout/rt-compile.rkt"
         "../../backend/rv64-prelayout/allocate.rkt"
         "../../backend/rv64-prelayout/image.rkt")

(define (lower-source src)
  (define forms (read-program-string src '<prelayout-rt-test>))
  (define mp (expand-program forms))
  (define-values (declared ddiags)
    (declare-rt-program (macro-program-modules mp) '(app)))
  (when (pair? ddiags) (error 'declare "~a" (diagnostics->string ddiags)))
  (define-values (raw rdiags) (parse-rt-program/raw declared))
  (when (pair? rdiags) (error 'parse "~a" (diagnostics->string rdiags)))
  (define-values (typed cdiags) (check-rt-program raw declared))
  (when (pair? cdiags) (error 'check "~a" (diagnostics->string cdiags)))
  (define-values (opt odiags) (optimize-rt-program typed declared))
  (when (pair? odiags) (error 'optimize "~a" (diagnostics->string odiags)))
  (define-values (sp sdiags) (compute-storage-plan opt declared))
  (when (pair? sdiags) (error 'storage "~a" (diagnostics->string sdiags)))
  (define-values (lir ldiags) (lower-rt-program opt declared sp))
  (when (pair? ldiags) (error 'lower "~a" (diagnostics->string ldiags)))
  (optimize-lir-program lir))

(define (compile-prelayout src)
  (compile-rt-lir-prelayout-image (lower-source src)))

;; Determinism + byte-level sanity of the new pipeline.
(define simple-src
  "(module (app) rt
     (define (main) s64
       (let (((s64 a) 10) ((s64 b) 32))
         (return (+ a b))))
     (entry main))")
(define simple-img (compile-prelayout simple-src))
(check-true (bytes? simple-img))
(check-true (> (bytes-length simple-img) 0))
(check-equal? simple-img (compile-prelayout simple-src))

;; Layout preservation / lowering already exercised by construction; make sure
;; allocation can produce both register and slot homes for real rt functions.
(define pressure-src
  (let* ([params (string-join (for/list ([i (in-range 25)])
                                (format "(s64 a~a)" i)) " ")]
         [args (string-join (for/list ([i (in-range 25)]) "1") " ")]
         [sum (let loop ([i 0] [acc "0"])
                (if (= i 25)
                    acc
                    (if (= i 0)
                        (loop 1 "a0")
                        (loop (add1 i) (format "(+ ~a a~a)" acc i)))))])
    (format
     "(module (app) rt
        (define (sum25 ~a) s64 ~a)
        (define (main) s64 (sum25 ~a))
        (entry main))"
     params sum args)))
(define-values (_asm _metadata allocs)
  (compile-rt-lir-prelayout-result (lower-source pressure-src)))
(check-true (pair? allocs))
(check-true (for/or ([a (in-list allocs)])
              (> (length (pcode-allocation-slot-pvregs a)) 0)))
(check-true (for/or ([a (in-list allocs)])
              (> (length (pcode-allocation-register-pvregs a)) 0)))

;; End-to-end execution checks under QEMU.
(define qemu (find-executable-path "qemu-system-riscv64"))
(unless qemu
  (printf "tests/backend/rv64-prelayout-rt: qemu checks skipped (qemu-system-riscv64 not found)\n")
  (exit 0))

(define (run-exit src expected who)
  (define img (compile-prelayout src))
  (define tmp (make-temporary-file "lang-prelayout-rt-~a.bin"))
  (call-with-output-file tmp #:exists 'replace
    (lambda (o) (write-bytes img o)))
  (define-values (proc out in err)
    (subprocess #f #f #f qemu
                "-machine" "virt"
                "-bios" "none"
                "-nographic"
                "-monitor" "none"
                "-serial" "none"
                "-smp" "1"
                "-m" "128M"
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
  (check-equal? status expected who))

(run-exit simple-src 42 "arithmetic")
(run-exit
 "(module (app) rt
    (define (main) b64
      (let (((b64 x) 41))
        (asm
          (bind ((inout x a) (temp t (b64))))
          (effects)
          (fixed-reg t x5)
          (addi t a 1)
          (addi a t 0))))
    (entry main))"
 42 "inline asm")
(run-exit
 "(module (app) rt
    (define (id (s64 x)) s64 x)
    (define (main) s64
      (let (((s64 a) (id 10)) ((s64 b) (id 20)))
        (return (+ a b a b))))
    (entry main))"
 60 "call-live forced slots")
(run-exit pressure-src 25 "high pressure spill")
(run-exit
 "(module (app) rt
    (define (loop (s64 x)) s64
      (if (= x 0)
          (return 42)
          (return (loop (- x 1)))))
    (define (main) s64 (return (loop 200000)))
    (entry main))"
 42 "direct tail recursion frame reuse")
(run-exit
 "(module (app) rt
    (define (count (s64 x)) s64
      (if (= x 0)
          (return 5)
          (return (lambda-ptr-call cptr (- x 1)))))
    (lambda-ptr cptr count)
    (define (main) s64 (return (count 100000)))
    (entry main))"
 5 "indirect lambda-ptr tail recursion")

(printf "tests/backend/rv64-prelayout-rt: ok\n")
