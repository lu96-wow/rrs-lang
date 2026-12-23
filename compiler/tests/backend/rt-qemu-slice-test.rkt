#lang racket/base

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/string
         racket/file
         racket/vector
         "../../common/api.rkt"
         "../../common/diagnostics.rkt"
         "../../lang/rt/frontend.rkt"
         "../../backend/rt/compile.rkt")

(define qemu (find-executable-path "qemu-system-riscv64"))

(define (compile-source-image src [name '<qemu-test>])
  (define-values (declared typed diags)
    (compile-rt-source/stages src name))
  (when (pair? diags)
    (error 'qemu-test "frontend failed: ~a" (diagnostics->string diags)))
  (compile-rt-typed-image typed declared))

(define (exit-code bytes expected who)
  (define tmp (make-temporary-file "lang-rt-qemu-~a.bin"))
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

(unless qemu
  (printf "tests/backend/rt-qemu-slice: skipped (qemu-system-riscv64 not found)\n")
  (exit 0))

;; 1. arithmetic + let -> 42
(define img1
  (compile-source-image
   "(module (app) rt
      (define (main) s64
        (let (((s64 a) 10) ((s64 b) 32))
          (return (+ a b))))
      (entry main))"))
(exit-code img1 42 "arithmetic/let")

;; 2. direct call + if -> 7
(define img2
  (compile-source-image
   "(module (app) rt
      (define (add (s64 x) (s64 y)) s64 (return (+ x y)))
      (define (main) s64
        (let (((s64 a) (add 10 32)))
          (if (= a 42) (return 7) (return 8))))
      (entry main))"))
(exit-code img2 7 "call/if")

;; 3. while loop -> 11
(define img3
  (compile-source-image
   "(module (app) rt
      (define (main) s64
        (let (((s64 i) 0) ((s64 s) 0))
          (begin
            (while (< i 5)
              (begin (set! s (+ s i)) (set! i (+ i 1))))
            (return s))))
      (entry main))"))
(exit-code img3 10 "while")

;; 4. multi-module globals init -> 47 (old slice case)
(define img4
  (compile-source-image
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
(exit-code img4 47 "multi-module globals/module init")


;; 5. cond macro -> 5
(define img5
  (compile-source-image
   "(module (app) rt
      (define (main) s64
        (cond [(= 1 2) (return 99)]
              [(= 2 2) (return 5)]
              [else (return 6)]))
      (entry main))"))
(exit-code img5 5 "cond macro")

;; 6. aggregate construction / field / array / deref / load-store -> 162
(define img6
  (compile-source-image
   "(module (app) rt
      (struct Pair ((s64 a) (s64 b)))
      (define (mk (s64 x)) Pair (make Pair (a x) (b (+ x 1))))
      (define (sum (Pair p)) s64 (+ (field-ref p a) (field-ref p b)))
      (define (main) s64
        (let (((Pair p) (mk 20))
              (((array s64 3) arr) (array-of s64 10 20 30))
              (((ptr s64) pa) (addr-of (field-ref p a))))
          (begin
            (set! (field-ref p b) 22)
            (set! (index-ref arr 1) 20)
            (store s64 pa 0 (+ (field-ref p a) (load s64 pa 0) (index-ref arr 2)))
            (+ (sum p) (load s64 pa 0)))))
      (entry main))"))
(exit-code img6 162 "aggregates/sret/place")

;; 7. aggregate global init -> 11
(define img7
  (compile-source-image
   "(module (app) rt
      (struct G ((s64 x) (s64 y)))
      (define (G g) (make G (x 5) (y 6)))
      (define (main) s64 (+ (field-ref g x) (field-ref g y)))
      (entry main))"))
(exit-code img7 11 "aggregate global init")

;; 8. inline asm with fixed temp -> 42
(define img8
  (compile-source-image
   "(module (app) rt
      (define (main) b64
        (let (((b64 x) 41))
          (asm
            (bind ((inout x a) (temp t (b64))))
            (effects)
            (fixed-reg t x5)
            (addi t a 1)
            (addi a t 0))))
      (entry main))"))
(exit-code img8 42 "inline asm")

;; 9. call-live values across call -> 91
(define img9
  (compile-source-image
   "(module (app) rt
      (define (id (s64 x)) s64 x)
      (define (inc (s64 x)) s64 (+ x 1))
      (define (main) s64
        (let (((s64 a) (id 10)) ((s64 b) (id 20)))
          (let (((s64 c) (inc 30)))
            (return (+ a b c a b)))))
      (entry main))"))
(exit-code img9 91 "call-live caller-save")

;; 10. high register pressure: 25 params spill and return 25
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
(define img10
  (compile-source-image
   (format
    "(module (app) rt
       (define (sum25 ~a) s64 ~a)
       (define (main) s64 (sum25 ~a))
       (entry main))"
    many-params many-sum many-args)))
(exit-code img10 25 "high pressure spill")


;; 11. casts / pointer arithmetic / compile-time queries -> 287
(define img11
  (compile-source-image
   "(module (app) rt
      (struct S ((b64 a) (b8 b)))
      (define (main) b64
        (let (((S s) (make S (a 40) (b 2)))
              (((ptr b64) p) (addr-of (field-ref s a)))
              ((s8 n) (truncate s8 255))
              ((b16 u) (zext b16 (truncate b8 200)))
              ((b64 e) (sext b64 n)))
          (- (+ (load b64 p 0)
                (zext b64 u)
                e
                (sizeof S)
                (alignof S)
                (offsetof S b)
                (array-bytes (array b64 2)))
             100)))
      (entry main))"))
(exit-code img11 187 "casts/ptr/queries")

;; 12. deep non-tail recursion crosses segmented-stack boundaries -> 42
(define img12
  (compile-source-image
   "(module (app) rt
      (define (loop (s64 x)) s64
        (if (= x 0)
            (return 42)
            (return (+ 0 (loop (- x 1))))))
      (define (main) s64 (return (loop 3000)))
      (entry main))"))
(exit-code img12 42 "segmented stack recursion")

(printf "tests/backend/rt-qemu-slice: ok\n")
