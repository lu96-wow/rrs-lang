#lang racket/base

;; First vertical slice: rt source -> macro expansion -> rt AST -> RV64 image
;; -> QEMU virt exit code check.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/file
         racket/string
         "../../driver.rkt"
         "../../abi/api.rkt")

(define qemu (find-executable-path "qemu-system-riscv64"))

(define (exit-code bytes expected who)
  (define tmp (make-temporary-file "lang-rt-slice-~a.bin"))
  (call-with-output-file tmp #:exists 'replace
    (lambda (o) (write-bytes bytes o)))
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
  (define finished (sync/timeout 5 (semaphore-peek-evt done)))
  (unless finished
    (subprocess-kill proc #t)
    (subprocess-wait proc))
  (close-input-port out)
  (close-input-port err)
  (define status (if finished (subprocess-status proc) 'timeout))
  (delete-file tmp)
  (check-equal? status expected who)
  (void))

(unless qemu
  (printf "tests/backend/rt-slice: skipped (qemu-system-riscv64 not found)\n")
  (exit 0))

;; arithmetic + let -> 42
(define img1
  (compile-rt-source
   "(module (app) rt
      (define (main) s64
        (let (((s64 a) 10) ((s64 b) 32))
          (return (+ a b))))
      (provide main))"))
(check-true (> (bytes-length img1) 0))
(exit-code img1 42 "arithmetic/let")

;; direct call + if/comparison -> 7
(define img2
  (compile-rt-source
   "(module (app) rt
      (define (main) s64
        (let (((s64 a) (add 10 32)))
          (if (= a 42) (return 7) (return 8))))
      (define (add (s64 x) (s64 y)) s64 (return (+ x y)))
      (provide main add))"))
(exit-code img2 7 "call/if")

;; default rt syntax module macro (cond) -> 5
(define img3
  (compile-rt-source
   "(module (app) rt
      (define (main) s64
        (cond [#t (return 5)] [else (return 6)]))
      (provide main))"))
(exit-code img3 5 "cond macro")

;; tail-call reuse: deep tail recursion uses constant stack
(define img4
  (compile-rt-source
   "(module (app) rt
      (define (main) s64 (return (loop 10000)))
      (define (loop (s64 x)) s64
        (if (= x 0) (return 42) (return (loop (- x 1)))))
      (provide main loop))"))
(exit-code img4 42 "tail call")

;; deep non-tail recursion crosses multiple stack segments and returns
(define img5
  (compile-rt-source
   "(module (app) rt
      (define (main) s64 (return (loop 10000)))
      (define (loop (s64 x)) s64
        (if (= x 0) (return 42) (return (+ 0 (loop (- x 1))))))
      (provide main loop))"))
(exit-code img5 42 "segmented stack recursion")

;; multi-module globals + module init order (data/bss/global set!):
;; g1=10 (data), gzero=0 (bss), g2=g1+5 (init), g3=g2+1 (init),
;; counter=5 (data), bump increments counter -> 6; main = 10+15+16+6 = 47.
(define img6
  (compile-rt-source
   "(module (base) rt
      (define (s64 g1) 10)
      (define (s64 gzero) 0)
      (define (s64 g2) (+ g1 5))
      (define (s64 counter) 5)
      (define (bump) s64 (begin (set! counter (+ counter 1)) (return counter)))
      (provide g1 gzero g2 counter bump))
    (module (app) rt
      (require (base))
      (define (s64 g3) (+ g2 1))
      (define (main) s64 (return (+ (+ (+ g1 g2) g3) (bump))))
      (provide g3 main))"))
(exit-code img6 47 "multi-module globals/module init")


;; b64 operations are unsigned: high-bit value compares above 0, divu/remu.
(define img7
  (compile-rt-source
   "(module (app) rt
      (define (main) s64
        (let (((b64 x) (neg 1)))
          (if (< x 0)
              (return 1)
              (if (> (/ x 2) 100)
                  (if (= (rem x 10) 5) (return 3) (return 4))
                  (return 5)))))
      (provide main))"))
(exit-code img7 3 "b64 unsigned ops")

;; s64 operations remain signed.
(define img8
  (compile-rt-source
   "(module (app) rt
      (define (main) s64
        (let (((s64 x) (neg 1)))
          (if (< x 0) (return 1) (return 2))))
      (provide main))"))
(exit-code img8 1 "s64 signed ops")

;; module-scoped private names + rename-out + require projections:
;; a.helper(10)=11 via (rename-out [fa f-a]); bb.helper(10)=110 via prefix-in;
;; main = 11 + 110 = 121.
(define img9
  (compile-rt-source
   "(module (a) rt
      (define (helper (s64 x)) s64 (return (+ x 1)))
      (define (fa) s64 (return (helper 10)))
      (provide (rename-out [fa f-a])))
    (module (bb) rt
      (define (helper (s64 x)) s64 (return (+ x 100)))
      (define (fb) s64 (return (helper 10)))
      (provide fb))
    (module (app) rt
      (require (rename-in (a) [f-a fa]) (prefix-in b- (bb)))
      (define (main) s64 (return (+ (fa) (b-fb))))
      (provide main))"))
(exit-code img9 121 "module scoped names + require/provide projections")


;; core when/while forms + unless macro desugaring to when/lnot:
;; i loops 0..4 summing 10; when true adds 1 -> 11; unless false does nothing.
(define img10
  (compile-rt-source
   "(module (app) rt
      (define (main) s64
        (let (((s64 i) 0) ((s64 sum) 0))
          (begin
            (while (< i 5)
              (set! sum (+ sum i))
              (set! i (+ i 1)))
            (unless (= sum 10) (set! sum 0))
            (when (= sum 10) (set! sum (+ sum 1)))
            (return sum))))
      (provide main))"))
(exit-code img10 11 "core when/while + unless")


;; narrow signed/unsigned integer wrapping: s8 127+1 -> -128; b8 255+1 -> 0
(define img11
  (compile-rt-source
   "(module (app) rt
      (define (main) s64
        (let (((s8 a) 127) ((b8 b) 255))
          (if (if (< (+ a 1) 0) (= (+ b 1) 0) #f)
              (return 1)
              (return 2))))
      (provide main))"))
(exit-code img11 1 "narrow int wrapping")

;; call-live values in registers across a call are saved/reloaded correctly:
;; a=10,b=20, helper(30)=31, result = 10+20+31 = 61.
(define img12
  (compile-rt-source
   "(module (app) rt
      (define (main) s64
        (let (((s64 a) 10) ((s64 b) 20))
          (let (((s64 c) (helper (+ a b))))
            (return (+ (+ a b) c)))))
      (define (helper (s64 x)) s64 (return (+ x 1)))
      (provide main helper))"))
(exit-code img12 61 "call-live caller-save")

;; high register pressure: 25 live parameters spill to reused frame slots and
;; still compute the correct result (25).
(define many-params
  (string-join (for/list ([i (in-range 25)]) (format "(s64 a~a)" i)) " "))
(define many-args
  (string-join (for/list ([i (in-range 25)]) "1") " "))
(define many-sum
  (let loop ([i 0] [acc "0"])
    (if (= i 25)
        acc
        (if (= i 0)
            (loop 1 "a0")
            (loop (add1 i) (format "(+ ~a a~a)" acc i))))))
(define img13
  (compile-rt-source
   (format
    "(module (app) rt
       (define (main) s64 (return (sum25 ~a)))
       (define (sum25 ~a) s64 (return ~a))
       (provide main sum25))"
    many-args many-params many-sum)))
(exit-code img13 25 "high pressure spill/slot reuse")

(printf "tests/backend/rt-slice: ok\n")
