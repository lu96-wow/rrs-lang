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

;; 13. lambda-ptr / call-ptr scalar -> 10
(define img13
  (compile-source-image
   "(module (app) rt
      (define (recv (bool b)) b64 (if b 10 20))
      (lambda-ptr recvptr recv)
      (define (main) b64 (lambda-ptr-call recvptr (= 1 1)))
      (entry main))"))
(exit-code img13 10 "lambda-ptr scalar call")

;; 14. call-ptr multi-arg and lambda-ptr passed as parameter -> 42
(define img14
  (compile-source-image
   "(module (app) rt
      (define (add3 (s64 a) (s64 b) (s64 c)) s64 (+ a b c))
      (lambda-ptr add3ptr add3)
      (define (apply1 ((lambda-ptr (s64) s64) f) (s64 x)) s64
        (return (lambda-ptr-call f x)))
      (define (inc (s64 x)) s64 (+ x 1))
      (define (main) s64
        (return (+ (lambda-ptr-call add3ptr 10 20 1)
                   (apply1 (lambda-ptr-ref inc) 10))))
      (entry main))"))
(exit-code img14 42 "call-ptr multi-arg + descriptor arg")

;; 15. indirect aggregate param/return (descriptor offsets + sret) -> 41
(define img15
  (compile-source-image
   "(module (app) rt
      (struct Pair ((s64 a) (s64 b)))
      (define (mk (s64 x)) Pair (make Pair (a x) (b (+ x 1))))
      (define (sum (Pair p)) s64 (+ (field-ref p a) (field-ref p b)))
      (lambda-ptr mkptr mk)
      (lambda-ptr sumptr sum)
      (define (main) s64
        (return (lambda-ptr-call sumptr (lambda-ptr-call mkptr 20))))
      (entry main))"))
(exit-code img15 41 "call-ptr aggregate arg/sret")

;; 16. direct tail recursion reuses the frame (no segment arena exhaustion)
(define img16
  (compile-source-image
   "(module (app) rt
      (define (loop (s64 x)) s64
        (if (= x 0)
            (return 42)
            (return (loop (- x 1)))))
      (define (main) s64 (return (loop 200000)))
      (entry main))"))
(exit-code img16 42 "tail recursion frame reuse")

;; 17. aggregate tailcall forwards the current sret pointer -> 7
(define img17
  (compile-source-image
   "(module (app) rt
      (struct Pair ((s64 a) (s64 b)))
      (define (mk (s64 x)) Pair
        (if (= x 0)
            (return (make Pair (a 3) (b 4)))
            (return (mk (- x 1)))))
      (define (main) s64
        (let (((Pair p) (mk 100)))
          (return (+ (field-ref p a) (field-ref p b)))))
      (entry main))"))
(exit-code img17 7 "aggregate tailcall sret forwarding")

;; 18. indirect tailcall through lambda-ptr (scalar + aggregate) -> 5
(define img18
  (compile-source-image
   "(module (app) rt
      (define (count (s64 x)) s64
        (if (= x 0)
            (return 5)
            (return (lambda-ptr-call cptr (- x 1)))))
      (lambda-ptr cptr count)
      (define (main) s64 (return (count 100000)))
      (entry main))"))
(exit-code img18 5 "tailcall-ptr fallback")

;; 19. global static materialization preserves observable init order -> 7
;; x is declared after runtime initializer y; y's helper must observe x as 0,
;; not a statically pre-materialized 7.
(define img19
  (compile-source-image
   "(module (app) rt
      (define (readx) s64 (return x))
      (define (s64 y) (readx))
      (define (s64 x) 7)
      (define (main) s64 (return (+ (* y 10) x)))
      (entry main))"))
(exit-code img19 7 "global init order preservation")

;; 20. in-place tailcall overflow path across segment boundary -> 42
(define img20
  (compile-source-image
   "(module (app) rt
      (define (big (s64 x)) s64
        (let ((((array s64 128) a) (make-zero (array s64 128))))
          (return (+ x (index-ref a 0)))))
      (define (descend (s64 n)) s64
        (if (= n 0)
            (return (big 42))
            (return (+ 0 (descend (- n 1))))))
      (define (main) s64 (return (descend 1500)))
      (entry main))"))
(exit-code img20 42 "tailcall overflow across segments")

;; 21. pointer backend: ptr-add/sub/diff/null, bitcast, deref raw, ptr params -> 52
(define img21
  (compile-source-image
   "(module (app) rt
      (struct S ((s64 a) (s64 b)))
      (define (bump ((ptr s64) p) (s64 d)) s64
        (let (((s64 old) (deref p)))
          (begin
            (set! (deref p) (+ old d))
            (return old))))
      (define (advance ((ptr s64) p) (b64 n)) (ptr s64)
        (return (ptr-add p n)))
      (define (main) s64
        (let (((S s) (make S (a 3) (b 4)))
              (((ptr s64) pf) (addr-of (field-ref s a)))
              (((ptr s64) pb) (advance pf 8))
              (((ptr s64) pback) (ptr-sub (ptr-add pf 16) 8))
              ((b64 pbits) (bitcast b64 pf))
              (((ptr s64) prt) (bitcast (ptr s64) pbits)))
          (begin
            (set! (deref raw s64 pf) (+ (bump (advance pf 0) 7) 8))
            (set! (deref pback) 20)
            (return (+ (deref prt)
                       (deref pb)
                       (load s64 (ptr-add pf 8) 0)
                       (ptr-diff (ptr-add pf 16) (ptr-add pf 8))
                       (if (ptr-null? (ptr-null)) 1 0))))))
      (entry main))"))
(exit-code img21 60 "pointer backend")

;; 22. lambda-ptr returned from function + high-pressure spilled target/args -> 36
(define many-sumf-params
  (string-join
   (for/list ([i (in-range 25)]) (format "(s64 a~a)" i)) " "))
(define many-sumf-add
  (string-join (for/list ([i (in-range 25)]) (format " a~a" i)) ""))
(define many-ones (string-join (for/list ([i (in-range 25)]) "1") " "))
(define img22
  (compile-source-image
   (format
    "(module (app) rt
       (define (inc (s64 x)) s64 (+ x 1))
       (define (getf) (lambda-ptr (s64) s64) (return (lambda-ptr-ref inc)))
       (define (apply2 ((lambda-ptr (s64) s64) f) (s64 a) (s64 b)) s64
         (return (+ (lambda-ptr-call f a) (lambda-ptr-call f b))))
       (define (sumf ((lambda-ptr (s64) s64) f) ~a) s64
         (let (((s64 r) (lambda-ptr-call f a0)))
           (return (+ r ~a))))
       (define (main) s64
         (return (+ (apply2 (getf) 19 20) (sumf (lambda-ptr-ref inc) ~a))))
       (entry main))"
    many-sumf-params many-sumf-add many-ones)))
(exit-code img22 68 "lambda-ptr return + spilled indirect call")

;; 23. tailcall-ptr aggregate return with sret forwarding -> 11
(define img23
  (compile-source-image
   "(module (app) rt
      (struct Pair ((s64 a) (s64 b)))
      (define (mk (s64 x)) Pair
        (if (= x 0)
            (return (make Pair (a 5) (b 6)))
            (return (lambda-ptr-call mkp (- x 1)))))
      (lambda-ptr mkp mk)
      (define (main) s64
        (let (((Pair p) (mk 100)))
          (return (+ (field-ref p a) (field-ref p b)))))
      (entry main))"))
(exit-code img23 11 "tailcall-ptr aggregate sret forwarding")

;; 24. convenience macros + multi-level pointers -> 42
(define img24
  (compile-source-image
   "(module (app) rt
      (struct Box ((s64 v) ((array s64 2) xs)))
      (define (main) s64
        (letrec (((s64 x) 7)
                 ((s64 check) (+ x 1)))
          (let ((((ptr s64) p1) (addr-of x))
                (((ptr (ptr s64)) pp) (addr-of p1))
                (((ptr (ptr s64)) nullpp) (null-ptr (ptr s64)))
                (((ptr s64) p1b) (addr->ptr s64 (ptr->addr p1)))
                ((Box b) (make Box (v 5) (xs (array-of s64 10 20))))
                (((ptr Box) pb) (addr-of b))
                (((ptr (ptr Box)) ppb) (addr-of pb))
                (((ptr s64) pv) (addr-field (deref (deref ppb)) v))
                (((ptr (array s64 2)) pxs) (addr-field (deref (deref ppb)) xs))
                (((ptr s64) px) (addr-index (field-ref (deref (deref ppb)) xs) 1)))
            (set! (deref (deref pp)) 15)
            (set-field! (deref (deref ppb)) v 5)
            (set-index! (field-ref (deref (deref ppb)) xs) 0 2)
            (return (+ (load s64 p1b 0)
                       (ptr-field (deref ppb) v)
                       (ptr-index pxs 0)
                       (deref px)
                       (if (ptr-null? nullpp) 0 100)
                       (if (= check 8) 0 100))))))
      (entry main))"))
(exit-code img24 42 "convenience macros + multi-level pointers")

;; 25. short-circuit and/or + dotimes/for-range + hygiene -> 42
(define img25
  (compile-source-image
   "(module (app) rt
      (define (s64 counter) 0)
      (define (bool flag) #f)
      (define (bump) bool
        (begin (set! counter (+ counter 1)) #t))
      (define (main) s64
        (let (((s64 acc) 0)
              ((s64 limit-v) 1)
              ((s64 start-v) 2))
          (begin
            (set! flag #f)
            (if (and flag (bump)) (set! acc (+ acc 100)) (begin))
            (set! flag #t)
            (if (and flag (bump)) (set! acc (+ acc 1)) (begin))
            (if (or flag (bump)) (set! acc (+ acc 2)) (begin))
            (set! flag #f)
            (if (or flag (bump)) (set! acc (+ acc 4)) (begin))
            (dotimes ((s64 i) 5)
              (set! acc (+ acc i limit-v)))
            (for-range ((s64 j) start-v 6)
              (set! acc (+ acc j)))
            (return (+ acc (if (= counter 2) 6 100)
                       (if (and) 0 100)
                       (if (or) 100 0))))))
      (entry main))"))
(exit-code img25 42 "short-circuit and/or + counting loops + hygiene")

(printf "tests/backend/rt-qemu-slice: ok\n")
