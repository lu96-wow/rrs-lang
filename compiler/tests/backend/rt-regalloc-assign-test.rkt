#lang racket/base

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/set
         racket/string
         racket/vector
         "../../abi/api.rkt"
         "../../common/api.rkt"
         "../../common/diagnostics.rkt"
         "../../reader/rt.rkt"
         "../../macro/expand-program.rkt"
         "../../macro/model.rkt"
         "../../lang/rt/types.rkt"
         "../../lang/rt/declarations.rkt"
         "../../lang/rt/declare.rkt"
         "../../lang/rt/parse.rkt"
         "../../lang/rt/check.rkt"
         "../../lang/rt/optimize.rkt"
         "../../lang/rt/storage.rkt"
         "../../lang/rt/lower.rkt"
         "../../backend/rt/ir.rkt"
         "../../backend/rt/analyzer.rkt"
         "../../backend/rt/liveness.rkt"
         "../../backend/rt/regalloc.rkt"
         "../../backend/rt/assign.rkt"
         "../../backend/rv64/target.rkt")

(define (lower-source src #:entry [entry '(app)])
  (define forms (read-program-string src '<regalloc-assign-test>))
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
  lir)

(define (function-named prog name)
  (or (for/first ([f (in-vector (lir-program-functions prog))]
                  #:when (equal? (lir-function-name f) name))
        f)
      (error 'test "missing function ~a" name)))

(define (located-function-named lp name)
  (or (for/first ([lf (in-vector (located-program-functions lp))]
                  #:when (equal? (lir-function-name (located-function-function lf))
                                 name))
        lf)
      (error 'test "missing located function ~a" name)))

(define (allocate-and-assign prog)
  (define lives
    (for/hash ([f (in-vector (lir-program-functions prog))])
      (values (lir-function-name f) (analyze-liveness f))))
  (define allocs
    (for/hash ([f (in-vector (lir-program-functions prog))])
      (define n (lir-function-name f))
      (values n (allocate-registers f (hash-ref lives n)))))
  (values (assign-program prog lives allocs) lives allocs))

(define (instr-has-vreg? inst)
  (define (o? x) (and x (lir-vreg? x)))
  (cond
    [(lir-param? inst) (o? (lir-param-dst inst))]
    [(lir-const? inst) (o? (lir-const-dst inst))]
    [(lir-mov? inst) (or (o? (lir-mov-dst inst)) (o? (lir-mov-src inst)))]
    [(lir-unop? inst) (or (o? (lir-unop-dst inst)) (o? (lir-unop-src inst)))]
    [(lir-binop? inst)
     (or (o? (lir-binop-dst inst)) (o? (lir-binop-a inst))
         (o? (lir-binop-b inst)))]
    [(lir-cast? inst)
     (or (o? (lir-cast-dst inst)) (o? (lir-cast-src inst)))]
    [(lir-load? inst) (or (o? (lir-load-dst inst)) (o? (lir-load-addr inst)))]
    [(lir-store? inst)
     (or (o? (lir-store-value inst)) (o? (lir-store-addr inst)))]
    [(lir-global-load? inst) (o? (lir-global-load-dst inst))]
    [(lir-global-store? inst) (o? (lir-global-store-value inst))]
    [(lir-addr-of? inst) (o? (lir-addr-of-dst inst))]
    [(lir-copy-bytes? inst)
     (or (o? (lir-copy-bytes-dst-addr inst))
         (o? (lir-copy-bytes-src-addr inst)))]
    [(lir-zero-bytes? inst) (o? (lir-zero-bytes-dst-addr inst))]
    [(lir-call? inst)
     (or (let ([d (lir-call-dst inst)]) (and d (o? d)))
         (let ([s (lir-call-sret inst)]) (and s (o? s)))
         (for/or ([a (in-vector (lir-call-args inst))])
           (if (lir-call-arg-raw? a)
               (o? (lir-call-arg-raw-operand a))
               (o? (lir-call-arg-aggregate-addr-operand a)))))]
    [(or (lir-call-ptr? inst) (lir-asm? inst)) #f]
    [else #f]))

(define (term-has-vreg? term)
  (define (o? x) (and x (lir-vreg? x)))
  (cond
    [(term-jump? term) #f]
    [(term-branch? term) (or (o? (term-branch-a term)) (o? (term-branch-b term)))]
    [(term-ret? term) (o? (term-ret-value term))]
    [(term-unreachable? term) #f]
    [(term-tailcall? term)
     (or (let ([s (term-tailcall-sret term)]) (and s (o? s)))
         (for/or ([a (in-vector (term-tailcall-args term))])
           (if (lir-call-arg-raw? a)
               (o? (lir-call-arg-raw-operand a))
               (o? (lir-call-arg-aggregate-addr-operand a)))))]
    [(term-tailcall-ptr? term)
     (or (o? (term-tailcall-ptr-target term))
         (let ([s (term-tailcall-ptr-sret term)]) (and s (o? s))))]
    [else #f]))

(define (check-located-no-vregs! lf)
  (define fn (located-function-function lf))
  (for ([b (in-vector (lir-function-blocks fn))])
    (for ([inst (in-vector (lir-block-instrs b))])
      (check-false (instr-has-vreg? inst)))
    (check-false (term-has-vreg? (lir-block-term b))))
  (check-equal? (vector-length (located-function-home lf))
                (lir-function-nvregs fn)))

(define (check-slots-dense! lf)
  (define fn (located-function-function lf))
  (define slots (lir-function-slots fn))
  (check-equal? (vector-length slots) (located-function-slot-count lf))
  (for ([s (in-vector slots)] [i (in-naturals)])
    (check-equal? (lir-slot-id s) i)))

;; The recorded allocation must describe the final homes, including vregs
;; demoted to spill slots after register allocation.
(define (check-home-allocation-consistent! lf)
  (define fn (located-function-function lf))
  (define alloc (located-function-allocation lf))
  (define home (located-function-home lf))
  (for ([v (in-range (lir-function-nvregs fn))])
    (define h (vector-ref home v))
    (if (allocation-spilled? alloc v)
        (check-true (lir-slot-op? h))
        (begin
          (check-true (lir-preg? h))
          (check-equal? (lir-preg-name h) (allocation-color alloc v))))))

;; ---------------------------------------------------------------------------
;; available registers and simple allocation

(check-equal? (length (available-registers)) 18)
(for ([r (in-list (available-registers))])
  (check-false (memq r rv64-emitter-scratch-registers))
  (check-false (memq r rv64-relax-scratch-registers))
  (check-false (riscv64-fixed-role-of-register
                (riscv64-register-number r))))

(define simple-prog
  (lower-source
   "(module (app) rt
      (define (add (s64 x) (s64 y)) s64 (+ x y))
      (define (main) s64 (add 10 32))
      (entry main))"))
(define-values (simple-located _sl _sa) (allocate-and-assign simple-prog))
(define simple-main (located-function-named simple-located
                                            "rt_fn_rel_app__runtime__main"))
(check-located-no-vregs! simple-main)
(check-slots-dense! simple-main)
(check-home-allocation-consistent! simple-main)
;; The main function only needs its argument constant in a register.
(define simple-alloc (hash-ref _sa "rt_fn_rel_app__runtime__main"))
(check-equal? (bitset-members (allocation-spilled simple-alloc)) '())

;; ---------------------------------------------------------------------------
;; fixed asm vreg is precolored and unspillable

(define asm-prog
  (lower-source
   "(module (app) rt
      (define (main) b64
        (let (((b64 x) 1))
          (asm
            (bind ((in x a) (out x o) (temp t (b64))))
            (effects)
            (fixed-reg t x5)
            (add t a 1)
            (add o t 0))))
      (entry main))"))
(define-values (asm-located asm-lives asm-allocs)
  (allocate-and-assign asm-prog))
(define asm-main (located-function-named asm-located
                                         "rt_fn_rel_app__runtime__main"))
(check-located-no-vregs! asm-main)
(check-slots-dense! asm-main)
(check-home-allocation-consistent! asm-main)
(define asm-alloc (hash-ref asm-allocs "rt_fn_rel_app__runtime__main"))
(define asm-fixed-ids (hash-keys (allocation-fixed-map asm-alloc)))
(check-equal? (length asm-fixed-ids) 1)
(define fixed-v (car asm-fixed-ids))
(check-equal? (allocation-color asm-alloc fixed-v) 't0)
(check-false (allocation-spilled? asm-alloc fixed-v))
(check-equal? (vector-ref (located-function-home asm-main) fixed-v)
              (lir-preg 't0))
;; The asm binding for the temp now references physical t0.
(define asm-ins
  (for*/first ([b (in-vector (lir-function-blocks
                              (located-function-function asm-main)))]
               [i (in-vector (lir-block-instrs b))]
               #:when (lir-asm? i))
    i))
(check-not-false asm-ins)
(check-true
 (for/or ([b (in-vector (lir-asm-descriptor-bindings (lir-asm-desc asm-ins)))]
          #:when (lir-asm-temp? b))
   (equal? (lir-asm-temp-vreg b) (lir-preg 't0))))

;; ---------------------------------------------------------------------------
;; call-live register-home values get reusable caller-save slots

(define call-prog
  (lower-source
   "(module (app) rt
      (define (id (s64 x)) s64 x)
      (define (main) s64
        (let (((s64 a) (id 10)) ((s64 b) (id 20)))
          (+ (id 30) a b a b a b a b a b)))
      (entry main))"))
(define-values (call-located call-lives call-allocs)
  (allocate-and-assign call-prog))
(define call-main (located-function-named call-located
                                          "rt_fn_rel_app__runtime__main"))
(check-located-no-vregs! call-main)
(check-slots-dense! call-main)
(check-home-allocation-consistent! call-main)
(define call-save-map (located-function-call-save-map call-main))
(check-true (> (hash-count call-save-map) 0))
(define call-save-lists (hash-values call-save-map))
(check-true (ormap (lambda (x) (pair? x)) call-save-lists))
(define call-slot-ids
  (append* (for/list ([pairs (in-list call-save-lists)])
             (map cdr pairs))))
(check-true (pair? call-slot-ids))
(for ([sid (in-list call-slot-ids)])
  (check-true (< sid (located-function-slot-count call-main)))
  (check-equal? (lir-slot-kind
                 (vector-ref (lir-function-slots
                              (located-function-function call-main))
                             sid))
                'spill))

;; ---------------------------------------------------------------------------
;; spill slot reuse across disjoint high-pressure phases

(define many-params
  (string-join (for/list ([i (in-range 25)]) (format "(b64 a~a)" i)) " "))
(define many-loads
  (string-join (for/list ([i (in-range 25)])
                 "(load b64 (ptr-null) 0)") " "))
(define many-sum
  (let loop ([i 0] [acc "a0"])
    (if (= i 25)
        acc
        (if (= i 0)
            (loop 1 "a0")
            (loop (add1 i) (format "(+ ~a a~a)" acc i))))))
(define reuse-prog
  (lower-source
   (format
    "(module (app) rt
       (define (sum25 ~a) b64 ~a)
       (define (main) b64
         (let (((b64 x) (sum25 ~a))
               ((b64 y) (sum25 ~a)))
           (+ x y)))
       (entry main))"
    many-params many-sum many-loads many-loads)))
(define-values (reuse-located reuse-lives reuse-allocs)
  (allocate-and-assign reuse-prog))
(define reuse-main (located-function-named reuse-located
                                           "rt_fn_rel_app__runtime__main"))
(check-located-no-vregs! reuse-main)
(check-slots-dense! reuse-main)
(check-home-allocation-consistent! reuse-main)
(define reuse-alloc (hash-ref reuse-allocs "rt_fn_rel_app__runtime__main"))
(define spilled-count (bitset-count (allocation-spilled reuse-alloc)))
(check-true (> spilled-count 0))
(define spill-map (located-function-spill-slot-map reuse-main))
(check-equal? (hash-count spill-map) spilled-count)
(define distinct-slots
  (remove-duplicates (hash-values spill-map)))
;; Disjoint phases allow multiple spilled vregs to share a slot.
(check-true (< (length distinct-slots) spilled-count))
(check-true (>= (length distinct-slots) 1))

;; The sum25 function itself spills under 25 simultaneously live parameters.
(define reuse-sum (located-function-named reuse-located
                                         "rt_fn_rel_app__runtime__sum25"))
(check-located-no-vregs! reuse-sum)
(check-slots-dense! reuse-sum)

(printf "tests/backend/rt-regalloc-assign: ok\n")
