#lang racket/base

;; rt syntax tests: combinations of multiple grammar productions.
;;
;; Single productions are covered by rt-syntax-individual-test.rkt.  These
;; cases check that forms compose: module protocol + replace + aggregates +
;; place chains, cond/unless hygiene + lambda-ptr + tail lowering, layout
;; queries + casts + memory, asm + globals + control flow, and nested errors.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/string
         racket/vector
         "../../common/api.rkt"
         "../../common/diagnostics.rkt"
         "../../reader/rt.rkt"
         "../../macro/expand-program.rkt"
         "../../macro/model.rkt"
         "../../lang/rt/frontend.rkt"
         "../../lang/rt/ast.rkt"
         "../../lang/rt/declare.rkt"
         "../../lang/rt/parse.rkt"
         "../../lang/rt/check.rkt"
         "../../lang/rt/optimize.rkt"
         "../../lang/rt/storage.rkt"
         "../../lang/rt/lower.rkt"
         "../../backend/rt/ir.rkt"
         (prefix-in drv: "../../driver.rkt"))

;; ---------------------------------------------------------------------------
;; helpers

(define (frontend-ok src [entry '(app)])
  (define-values (p d)
    (compile-rt-source/diags src '<syntax-combination> #:entry entry))
  (unless p
    (eprintf "compile failed: ~a\nSRC:\n~a\n" (diagnostics->string d) src))
  (check-not-false p)
  p)

(define (frontend-err src [entry '(app)] [rx #f])
  (define-values (p d)
    (compile-rt-source/diags src '<syntax-combination> #:entry entry))
  (unless (not p)
    (eprintf "expected failure but compiled:\n~a\n" src))
  (check-false p)
  (check-true (pair? d))
  (when rx
    (define txt (diagnostics->string d))
    (unless (regexp-match? rx txt)
      (eprintf "diagnostic mismatch\n  expected ~a\n  got ~a\n" rx txt))
    (check-true (regexp-match? rx txt)))
  (void))

(define (full-ok src [entry '(app)])
  (define-values (image iface artifact)
    (drv:compile-rt-source/all src '<syntax-combination> #:entry entry))
  (check-true (bytes? image))
  (check-true (> (bytes-length image) 0))
  (void))

(define (full-err src [entry '(app)] [rx #f])
  (with-handlers
      ([diagnostic-exn?
        (lambda (e)
          (define d (diagnostic-exn-diagnostics e))
          (check-true (pair? d))
          (when rx
            (define txt (diagnostics->string d))
            (unless (regexp-match? rx txt)
              (eprintf "diagnostic mismatch\n  expected ~a\n  got ~a\n" rx txt))
            (check-true (regexp-match? rx txt)))
          (void))])
    (drv:compile-rt-source/all src '<syntax-combination> #:entry entry)
    (error 'full-err "expected failure, program compiled:\n~a" src)))

(define (lower-source src [entry '(app)])
  (define forms (read-program-string src '<syntax-combination>))
  (define mp (expand-program forms))
  (define-values (declared ddiags)
    (declare-rt-program (macro-program-modules mp) entry))
  (unless declared (error 'declare "~a" (diagnostics->string ddiags)))
  (define-values (raw rdiags) (parse-rt-program/raw declared))
  (unless raw (error 'parse "~a" (diagnostics->string rdiags)))
  (define-values (typed cdiags) (check-rt-program raw declared))
  (unless typed (error 'check "~a" (diagnostics->string cdiags)))
  (define-values (opt odiags) (optimize-rt-program typed declared))
  (unless opt (error 'optimize "~a" (diagnostics->string odiags)))
  (define-values (sp sdiags) (compute-storage-plan opt declared))
  (unless sp (error 'storage "~a" (diagnostics->string sdiags)))
  (define-values (lir ldiags) (lower-rt-program opt declared sp))
  (unless lir (error 'lower "~a" (diagnostics->string ldiags)))
  (values lir declared opt))

(define (function-named lir name)
  (or (for/first ([f (in-vector (lir-program-functions lir))]
                  #:when (equal? (lir-function-name f) name))
        f)
      (error 'test "missing lir function ~a" name)))

(define (main-body p)
  (define m (vector-ref (rt-program-modules p) 0))
  (define f
    (for/first ([f (in-vector (rt-module-functions m))]
                #:when (eq? (rt-function-source-name f) 'main))
      f))
  (rt-function-body f))

(define (func-body p name)
  (define m (vector-ref (rt-program-modules p) 0))
  (define f
    (for/first ([f (in-vector (rt-module-functions m))]
                #:when (eq? (rt-function-source-name f) name))
      f))
  (rt-function-body f))

(define (unwrap-single-block e)
  (let loop ([x e])
    (if (and (rt-block? x)
             (= (vector-length (rt-block-exprs x)) 1))
        (loop (vector-ref (rt-block-exprs x) 0))
        x)))

;; ---------------------------------------------------------------------------
;; 1. module protocol + replace + structs + calls

(void
 (full-ok
  #<<RTCOMBO
(module (base) rt
  (struct Point ((b64 x) (b64 y)))
  (define (b64 base-g) 10)
  (define (origin) Point (make Point (x 0) (y 0)))
  (define (bump (b64 n)) b64 (+ n base-g))
  (provide (all-defined-out)))
(module (mid) rt
  (require (except-in (base) bump))
  (begin (provide (struct-out Point)
                  (all-from-out (base))
                  (rename-out (base-g g))))
  (define (unused) b64 0))
(module (app) rt
  (require (only-in (mid) (value g) (value origin) (type Point)))
  (require (rename-in (base) (bump inc)))
  (define (b64 twice) 99)
  (replace (define (twice (b64 x)) b64 (inc (inc x))))
  (define (main) b64
    (let (((Point p) (origin)))
      (begin
        (set! (field-ref p x) g)
        (+ (field-ref p x) (twice (field-ref p y))))))
  (entry main))
RTCOMBO
  ))

;; all-from-out re-export and prefix-out/except-out compose across modules
(void
 (full-ok
  #<<RTCOMBO2
(module (a) rt
  (struct S ((b64 x)))
  (define (b64 g) 1)
  (define (mk (b64 x)) S (make S (x x)))
  (provide (struct-out S) g mk))
(module (b) rt
  (require (a))
  (provide (except-out (all-from-out (a)) g)
           (prefix-out p: (rename-out (mk make)))))
(module (app) rt
  (require (only-in (b) (type S) p:make))
  (define (main) b64
    (let (((S s) (p:make 7)))
      (field-ref s x)))
  (entry main))
RTCOMBO2
  ))

;; conflict/replace diagnostics when forms combine
(frontend-err
 #<<RTBAD
(module (base) rt (define (b64 g) 1) (provide g))
(module (app) rt
  (require (base))
  (define (b64 h) 2)
  (provide (rename-out (g same)) (rename-out (h same)))
  (define (main) b64 1)
  (entry main))
RTBAD
 '(app) #rx"conflict")

;; ---------------------------------------------------------------------------
;; 2. layout + nested aggregate + query folding golden

(define layout-src
  #<<RTLayout
(module (app) rt
  (struct Inner ((b8 tag) (b64 v)))
  (struct Outer (align 16)
    ((Inner inner)
     ((array Inner 2) arr)
     ((array b8 2))
     (b8 tail)))
  (define (main) b64
    (+ (sizeof Inner)
       (sizeof Outer)
       (alignof Outer)
       (offsetof Inner v)
       (offsetof Outer arr)
       (offsetof Outer tail)
       (array-bytes (array Inner 2))))
  (entry main))
RTLayout
  )

(define layout-opt (frontend-ok layout-src))
(define body-layout (unwrap-single-block (main-body layout-opt)))
;; Inner=16; Outer=64 (align 16); align=16; Inner.v=8; Outer.arr=16;
;; Outer.tail=50 (after 2-byte hole); array-bytes = 2 * 16 = 32 => total 202.
(check-true (rt-int? body-layout))
(check-equal? (rt-int-value body-layout) 202)
(check-equal? (rt-int-type body-layout) 'b64)

;; malformed layout nested in a struct field still diagnoses
(frontend-err
 "(module (app) rt
    (struct L (align 8) ((L self)))
    (define (main) b64 1) (entry main))"
 '(app) #rx"recursive")

;; ---------------------------------------------------------------------------
;; 3. aggregate values: by-value args, sret return, whole copy, place chain, memory

(void
 (full-ok
  #<<RTAgg
(module (app) rt
  (struct Inner ((b8 tag) (b64 v)))
  (struct Outer (align 16)
    ((Inner inner)
     ((array Inner 2) arr)
     (b8 tail)))
  (define (mk-inner (b64 v)) Inner (make Inner (tag 1) (v v)))
  (define (mk-outer (b64 x)) Outer
    (make Outer
      (inner (mk-inner x))
      (arr (array-of Inner (mk-inner 2) (mk-inner 3)))
      (tail 9)))
  (define (sum-inner (Inner i)) b64
    (+ (zext b64 (field-ref i tag)) (field-ref i v)))
  (define (sum-outer (Outer o)) b64
    (+ (sum-inner (field-ref o inner))
       (sum-inner (index-ref (field-ref o arr) 0))
       (sum-inner (index-ref (field-ref o arr) 1))
       (zext b64 (field-ref o tail))))
  (define (main) b64
    (let (((Outer o) (mk-outer 5))
          ((Outer copy) (make-zero Outer))
          (((ptr b64) p) (addr-of (field-ref (field-ref o inner) v)))
          ((b64 total) 0))
      (begin
        (set! copy o)
        (store b64 p 0 (+ (load b64 p 0) 10))
        (set! total (+ (sum-outer copy) (sum-outer o)))
        total)))
  (entry main))
RTAgg
  ))

;; nominal aggregate mismatch through nested call arguments
(frontend-err
 #<<RTBadAgg
(module (app) rt
  (struct A ((b64 x)))
  (struct B ((b64 x)))
  (struct Wrap ((A a) ((array B 2) bs)))
  (define (f (Wrap w)) b64 (field-ref (field-ref w a) x))
  (define (main) b64
    (let (((Wrap w) (make Wrap (a (make B (x 1)))
                              (bs (array-of B (make B (x 2)) (make B (x 3)))))))
      (f w)))
  (entry main))
RTBadAgg
 '(app))

(frontend-err
 #<<RTBadAgg2
(module (app) rt
  (struct A ((b64 x)))
  (struct B ((b64 x)))
  (define (take-a (A a)) b64 (field-ref a x))
  (define (main) b64 (take-a (make B (x 1))))
  (entry main))
RTBadAgg2
 '(app) #rx"type")

;; ---------------------------------------------------------------------------
;; 4. control flow + never + cond/unless + lambda-ptr + tail positions

(define control-src
  #<<RTControl
(module (app) rt
  (define (recv (bool b)) b64 (if b 1 0))
  (lambda-ptr rp recv)
  (define (spin) never (while #t (begin)))
  (define (tail (b64 x)) b64
    (if (= x 0) 0 (tail (- x 1))))
  (define (tailp (b64 x)) b64
    (lambda-ptr-call rp (= x 0)))
  (define (zero? (b64 x)) bool
    (cond
      [(= x 0)]
      [else #f]))
  (define (classify (b64 x)) b64
    (let (((b64 y) (+ x 1)))
      (begin
        (define (b64 z)
          (begin
            (unless (= y 0)
              (when (= y 1) (set! y 2)))
            1))
        (cond
          [(= y 0) (return 0)]
          [(= y 2) => rp]
          [else (tail y)]))))
  (define (cc) b64
    (cond
      [(= 1 2) 10]
      [(= 2 2) 20]
      [else 30]))
  (define (main) b64
    (let (((b64 a) (classify 1))
          ((bool z) (zero? 0)))
      (if z
          (if (= a 1) (tailp 0) (tail 3))
          (if #f (spin) 0))))
  (entry main))
RTControl
  )

(define-values (lir-control declared-control opt-control)
  (lower-source control-src))

;; tail recursion and indirect tail calls become tailcall terminators
(define tail-fn (function-named lir-control "rt_fn_rel_app__runtime__tail"))
(check-true
 (for/or ([b (in-vector (lir-function-blocks tail-fn))])
   (term-tailcall? (lir-block-term b))))
(define tailp-fn (function-named lir-control "rt_fn_rel_app__runtime__tailp"))
(check-true
 (for/or ([b (in-vector (lir-function-blocks tailp-fn))])
   (term-tailcall-ptr? (lir-block-term b))))

;; cond => inside tail context also lowers to tailcall-ptr
(define classify-fn (function-named lir-control "rt_fn_rel_app__runtime__classify"))
(check-true
 (for/or ([b (in-vector (lir-function-blocks classify-fn))])
   (term-tailcall-ptr? (lir-block-term b))))

;; constant cond is folded by optimize; lowering emits no conditional branch
(define cc-fn (function-named lir-control "rt_fn_rel_app__runtime__cc"))
(check-false
 (for/or ([b (in-vector (lir-function-blocks cc-fn))])
   (term-branch? (lir-block-term b))))
;; and the folded constant survives to LIR
(check-true
 (for/or ([b (in-vector (lir-function-blocks cc-fn))])
   (for/or ([ins (in-vector (lir-block-instrs b))])
     (and (lir-const? ins) (= (lir-const-value ins) 20)))))

;; never function via while #t lowers without a return terminator
(define spin-fn (function-named lir-control "rt_fn_rel_app__runtime__spin"))
(check-false
 (for/or ([b (in-vector (lir-function-blocks spin-fn))])
   (term-ret? (lir-block-term b))))

;; hygiene: user names identical to cond macro's internal cond-tmp do not capture
(void
 (full-ok
  #<<RTHygiene
(module (app) rt
  (struct S ((b64 cond-tmp)))
  (define (b64 S) 5)
  (define (cond-tmp (bool b)) b64 (if b 1 0))
  (lambda-ptr cond-tmp-ptr cond-tmp)
  (define (main) b64
    (let (((S cond-tmp) (make S (cond-tmp (cond-tmp #t)))))
      (let (((bool x) (= (field-ref cond-tmp cond-tmp) S)))
        (begin
          (define (b64 nil) 0)
          (define (b64 cond-tmp) (if x 2 3))
          (cond
            [(= cond-tmp 2) => cond-tmp-ptr]
            [else 0])))))
  (entry main))
RTHygiene
  ))

;; ---------------------------------------------------------------------------
;; 5. inline asm + globals + control flow + macro cond

(void
 (full-ok
  #<<RTAsm
(module (app) rt
  (define (b64 counter) 3)
  (define (add-asm (b64 x)) b64
    (let (((b64 y) (+ x 1)))
      (begin
        (asm
          (bind ((inout counter c)
                 (in x a)
                 (out y o)
                 (temp t (b64))))
          (effects :trap)
          (fixed-reg t x5)
          (addi t a 0)
          (add o t 0)
          (addi c c 1)
          (ecall))
        y)))
  (define (main) b64
    (let (((b64 v) (add-asm 4)))
      (cond
        [(= v 5) counter]
        [else 0])))
  (entry main))
RTAsm
  ))

;; invalid asm buried inside nested control flow reports a diagnostic with loc
(let-values ([(p d)
              (compile-rt-source/diags
               #<<RTBadAsm
(module (app) rt
  (define (main) b64
    (let (((b64 x) 1))
      (if #t
          (asm (bind ((inout x a))) (effects) (j 4))
          x)))
  (entry main))
RTBadAsm
               '<syntax-combination> #:entry '(app))])
  ;; frontend accepts the asm surface; backend analysis rejects control flow
  (unless p
    (error 'test "frontend unexpectedly rejected valid asm surface: ~a"
           (diagnostics->string d))))
(full-err
 #<<RTBadAsm2
(module (app) rt
  (define (main) b64
    (let (((b64 x) 1))
      (if #t
          (asm (bind ((inout x a))) (effects) (j 4))
          x)))
  (entry main))
RTBadAsm2
 '(app) #rx"forbidden")

;; ---------------------------------------------------------------------------
;; 6. module globals/init order + mixed constant/runtime initializers

(void
 (full-ok
  #<<RTGlobals
(module (a) rt
  (define (b64 ga) (+ 1 2))
  (define (b64 gb) (+ ga 4))
  (provide ga gb))
(module (app) rt
  (require (a))
  (define (b64 gc) (+ gb 5))
  (define (s64 counter) 0)
  (define (bump) s64
    (begin
      (set! counter (+ counter 1))
      counter))
  (define (main) b64
    (+ gc (truncate b64 (bump))))
  (entry main))
RTGlobals
  ))

;; ---------------------------------------------------------------------------
;; 6b. Racket-style nested protocols + macro exports + explicit shadow

(void
 (full-ok
  #<<RTMacroProto
(module (ma) rt
  (define-syntax twice (syntax-rules () [(_ e) (begin e e)]))
  (define-syntax thrice (syntax-rules () [(_ e) (begin e e e)]))
  (provide (combine-out
            (prefix-out m: (rename-out (twice dup)))
            thrice)))
(module (mb) rt
  (require (ma))
  (begin
    (provide (combine-out
              (except-out (all-from-out (ma)) thrice)
              (rename-out (thrice use:thrice)))))
  (define (unused) b64 0))
(module (app) rt
  (require (combine-in
            (only-in (mb) (macro m:dup))
            (rename-in (prefix-in p: (only-in (mb) (macro use:thrice)))
                       (p:use:thrice run3))))
  (define (main) b64
    (let (((b64 x) 0))
      (begin
        (m:dup (set! x (+ x 1)))
        (run3 (set! x (+ x 1)))
        x)))
  (entry main))
RTMacroProto
  ))

;; different macro identities conflict; replace is the explicit shadow op
(full-err
 #<<RTMacroConflict
(module (a) rt
  (define-syntax pick (syntax-rules () [(_ e) e]))
  (provide pick))
(module (b) rt
  (define-syntax pick (syntax-rules () [(_ e) 0]))
  (provide pick))
(module (app) rt
  (require (a) (b))
  (define (main) b64 (pick 1))
  (entry main))
RTMacroConflict
 '(app) #rx"conflicting macro imports")

(void
 (full-ok
  #<<RTMacroShadow
(module (a) rt
  (define-syntax pick (syntax-rules () [(_ e) e]))
  (provide pick))
(module (b) rt
  (define-syntax pick (syntax-rules () [(_ e) 0]))
  (provide pick))
(module (app) rt
  (require (a))
  (replace (require (b)))
  (define (main) b64 (pick 1))
  (entry main))
RTMacroShadow
  ))

;; nested require/provide combine with replace shadowing a runtime import
(void
 (full-ok
  #<<RTRuntimeShadow
(module (a) rt (define (b64 x) 1) (provide x))
(module (b) rt (define (b64 x) 2) (provide (prefix-out b: (value x))))
(module (app) rt
  (require (combine-in (only-in (a) x) (b)))
  (replace (require (b)))
  (define (main) b64 (+ x b:x))
  (entry main))
RTRuntimeShadow
  ))

;; ---------------------------------------------------------------------------
;; 7. nested negative combinations

(frontend-err
 #<<RTBadCond
(module (app) rt
  (define (main) b64
    (let (((b64 x) 1))
      (cond
        [(= x x) (unless x (begin)) 2]
        [else 3])))
  (entry main))
RTBadCond
 '(app) #rx"bool")

(frontend-err
 #<<RTBadPlace
(module (app) rt
  (struct S ((b64 1)))
  (define (main) b64 1)
  (entry main))
RTBadPlace
 '(app) #rx"field name")

(frontend-err
 #<<RTBadPlace2
(module (app) rt
  (struct S ((b64 x)))
  (define (main) b64
    (let (((S s) (make S (x 1)))
          (((array b64 2) a) (array-of b64 1 2))
          ((s64 i) 0))
      (index-ref (field-ref a x) i)))
  (entry main))
RTBadPlace2
 '(app) #rx"field-ref|struct place")

(frontend-err
 #<<RTBadPlace3
(module (app) rt
  (struct S ((array (array b64 2) 3) cells))
  (define (main) b64
    (let (((S s) (make-zero S)))
      (index-ref (field-ref s cells) 1)))
  (entry main))
RTBadPlace3
 '(app) #rx"b64|type")

;; ---------------------------------------------------------------------------
;; 8. convenience macros + multi-level pointers/aggregates

(void
 (full-ok
  #<<RTConvenienceCombo
(module (app) rt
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
        (+ (load s64 p1b 0)
           (ptr-field (deref ppb) v)
           (ptr-index pxs 0)
           (deref px)
           (load s64 pv 0)
           (if (ptr-null? nullpp) 0 100)
           (if (= check 8) 0 100)))))
  (entry main))
RTConvenienceCombo
 ))

(printf "tests/lang/rt-syntax-combination: ok\n")
