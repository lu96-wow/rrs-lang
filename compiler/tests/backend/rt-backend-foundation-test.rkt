#lang racket/base

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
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
         "../../lang/rt/diagnostic.rkt"
         "../../backend/rt/ir.rkt"
         "../../backend/rt/asm-analysis.rkt"
         "../../backend/rt/analyzer.rkt"
         "../../backend/rt/liveness.rkt"
         "../../backend/rt/verify.rkt"
         "../../backend/rv64/target.rkt")

;; ---------------------------------------------------------------------------
;; ABI single source sanity

;; Flat image sections are each 10 MiB and do not overlap stack/heap regions.
(check-equal? (- rv64-image-code-end rv64-image-code-start) #xA00000)
(check-equal? (- rv64-image-rodata-end rv64-image-rodata-start) #xA00000)
(check-equal? (- rv64-image-data-end rv64-image-data-start) #xA00000)
(check-equal? (- rv64-image-bss-end rv64-image-bss-start) #xA00000)
(check-equal? rv64-image-code-end rv64-image-rodata-start)
(check-equal? rv64-image-rodata-end rv64-image-data-start)
(check-equal? rv64-image-data-end rv64-image-bss-start)
(check-true (<= rv64-image-bss-end rv64-boot-stack-address))

(check-equal? abi-frame-header-bytes 16)
(check-equal? abi-frame-alignment 16)
(check-equal? (riscv64-fixed-role-register 'sfp) 27)
(check-equal? (riscv64-fixed-role-register 'seg) 23)
(check-equal? (riscv64-fixed-role-register 'rv) 10)
(check-equal? R-sfp (riscv64-abi-name 27))
(check-equal? R-rv (riscv64-abi-name 10))
(check-true (andmap (lambda (r) (and (memq r riscv64-scratch-registers) #t))
                    rv64-emitter-scratch-registers))
(check-true (and (not (member R-t5 rv64-emitter-scratch-registers)) #t))

;; ---------------------------------------------------------------------------
;; helpers

(define (lower-source src #:entry [entry '(app)])
  (define forms (read-program-string src '<backend-foundation-test>))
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

(define (verify-ok! lir)
  (define-values (out diags) (verify-lir-program lir))
  (unless out
    (error 'verify "~a" (diagnostics->string diags)))
  (check-equal? out lir))

(define (verify-fail! lir)
  (define-values (out diags) (verify-lir-program lir))
  (check-false out)
  (check-true (pair? diags))
  (for ([d (in-list diags)])
    (check-true (location? (diagnostic-srcloc d))))
  (void))

(define (function-named lir name)
  (or (for/first ([f (in-vector (lir-program-functions lir))]
                  #:when (equal? (lir-function-name f) name))
        f)
      (error 'test "missing lir function ~a" name)))

;; ---------------------------------------------------------------------------
;; verify accepts full lower output across scalar/control/global/call/aggregate/
;; place/cast/lambda-ptr/asm and module init/start functions.

(define lir-scalar
  (lower-source
   "(module (app) rt
      (define (b64 g0) 0)
      (define (b64 g1) (+ 1 2))
      (define (add (b64 x) (b64 y)) b64 (+ x y))
      (define (main) b64
        (let (((b64 i) 0) ((b64 s) 0))
          (begin
            (while (< i 3)
              (begin (set! s (add s i)) (set! i (+ i 1))))
            (if (= s 3) (+ s g1 g0) 0))))
      (entry main))"))
(verify-ok! lir-scalar)

(define lir-agg
  (lower-source
   "(module (app) rt
      (struct Pair ((b64 a) (b8 b)))
      (define (mk (b64 x)) Pair (make Pair (a x) (b 9)))
      (define (sum (Pair p)) b64 (+ (field-ref p a) (zext b64 (field-ref p b))))
      (define (main) b64
        (let (((Pair p) (mk 7))
              (((array b64 3) arr) (array-of b64 1 2 3))
              (((ptr b64) pv) (addr-of (field-ref p a))))
          (begin
            (set! (deref pv) (index-ref arr 1))
            (store b64 pv 0 (+ (field-ref p a) (sum p)))
            (+ (load b64 pv 0) (sext b64 (truncate s8 -1))))))
      (entry main))"))
(verify-ok! lir-agg)

(define lir-lambda
  (lower-source
   "(module (app) rt
      (define (recv (bool b)) b64 (if b 10 20))
      (lambda-ptr recvptr recv)
      (define (main) b64
        (lambda-ptr-call recvptr (= 1 1)))
      (entry main))"))
(verify-ok! lir-lambda)

(define lir-asm-prog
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
(verify-ok! lir-asm-prog)

(define lir-const-branch
  (lower-source
   "(module (app) rt
      (define (main) b64 (if #f (/ 1 0) 7))
      (entry main))"))
(verify-ok! lir-const-branch)

;; Constant test lowers without creating branch blocks.
(define lir-both-return
  (lower-source
   "(module (app) rt
      (define (main) b64
        (if (= 1 1) (return 3) (return 4)))
      (entry main))"))
(verify-ok! lir-both-return)
(check-equal? (vector-length
               (lir-function-blocks
                (function-named lir-both-return
                                "rt_fn_rel_app__runtime__main")))
              1)

;; Non-constant if with both arms returning: the unreachable join is pruned.
(define lir-dynamic-both-return
  (lower-source
   "(module (app) rt
      (define (main) b64
        (if (< (load b64 (ptr-null) 0) 0)
            (return 3)
            (return 4)))
      (entry main))"))
(verify-ok! lir-dynamic-both-return)
(check-equal? (vector-length
               (lir-function-blocks
                (function-named lir-dynamic-both-return
                                "rt_fn_rel_app__runtime__main")))
              3)


;; Lowering drops plan vregs for unreachable/unexecuted locals instead of
;; leaving undefined vregs for verify.
(define lir-dead-locals
  (lower-source
   "(module (app) rt
      (define (main) s64
        (begin (return 1) (let (((s64 x) 2)) x)))
      (entry main))"))
(verify-ok! lir-dead-locals)

(define lir-never-let
  (lower-source
   "(module (app) rt
      (define (main) s64
        (let (((s64 x) (return 1))) x))
      (entry main))"))
(verify-ok! lir-never-let)

(define lir-unused-define
  (lower-source
   "(module (app) rt
      (define (main) s64 (begin (define (s64 x)) 42))
      (entry main))"))
(verify-ok! lir-unused-define)

;; ---------------------------------------------------------------------------
;; verify rejects malformed LIR

(verify-fail!
 (lir-program "%rt-start"
              (vector
               (lir-function "%rt-start" 0 'void 0 #() #f (vector (lir-block 'entry (vector) #f)) #f))
              #()))

(verify-fail!
 (lir-program "%rt-start"
              (vector
               (lir-function "%rt-start" 0 'void 0 #() #f (vector
                              (lir-block 'entry
                                         (vector (lir-const (lir-vreg 0) 1 #f))
                                         (term-ret #f #f))) #f))
              #()))

(verify-fail!
 (lir-program "%rt-start"
              (vector
               (lir-function "%rt-start" 0 'void 0 #() #f (vector
                              (lir-block 'entry
                                         (vector)
                                         (term-jump 'missing #f))) #f))
              #()))

(verify-fail!
 (lir-program "%rt-start"
              (vector
               (lir-function "%rt-start" 0 'void 1 #() #f (vector
                              (lir-block 'entry
                                         (vector)
                                         (term-ret #f #f))) #f))
              #()))

(verify-fail!
 (lir-program "%rt-start"
              (vector
               (lir-function "%rt-start" 0 'b64 1 #() #f (vector
                              (lir-block 'entry
                                         (vector
                                          (lir-const (lir-vreg 0) 1 #f))
                                         (term-ret (lir-vreg 0) #f))
                              (lir-block 'entry
                                         (vector)
                                         (term-ret (lir-vreg 0) #f))) #f))
              #()))

;; direct call argument type must match the callee parameter slot type
(verify-fail!
 (lir-program
  'main
  (vector
   (lir-function 'callee 1 's64 1 (vector (lir-slot 0 'param 's64 8 8 "x" #f)) #f (vector
                  (lir-block 'entry
                             (vector (lir-param (lir-vreg 0) 0 #f))
                             (term-ret (lir-vreg 0) #f))) #f)
   (lir-function 'main 0 's64 2 #() #f (vector
                  (lir-block 'entry
                             (vector
                              (lir-const (lir-vreg 0) 1 #f)
                              (lir-call (lir-vreg 1) 'callee
                                        (vector
                                         (lir-call-arg-raw
                                          (lir-vreg 0) 'b64 8 8 0))
                                        #f #f))
                             (term-ret (lir-vreg 1) #f))) #f))
  #()))

;; tailcall return type must match caller return type
(verify-fail!
 (lir-program
  'main
  (vector
   (lir-function 'callee 0 's64 1 #() #f (vector
                  (lir-block 'entry
                             (vector (lir-const (lir-vreg 0) 1 #f))
                             (term-ret (lir-vreg 0) #f))) #f)
   (lir-function 'main 0 'void 0 #() #f (vector
                  (lir-block 'entry
                             (vector)
                             (term-tailcall 'callee #() #f #f))) #f))
  #()))

;; tailcall-ptr signature return type must match caller return type
(verify-fail!
 (lir-program
  'main
  (vector
   (lir-function 'main 0 'void 1 #() #f (vector
                  (lir-block 'entry
                             (vector (lir-const (lir-vreg 0) 0 #f))
                             (term-tailcall-ptr
                              (lir-vreg 0)
                              (rt-signature #() 's64)
                              #() #f #f))) #f))
  #()))

;; ---------------------------------------------------------------------------
;; analyzer: uses/defs/effects/clobbers for scalar, call args, aggregate memory

(define param-info
  (analyze-instr (lir-param (lir-vreg 0) 0 #f)))
(check-equal? (inst-info-uses param-info) '())
(check-equal? (inst-info-defs param-info) '(0))
(check-true (info-pure? param-info))

(define add-info
  (analyze-instr (lir-binop '+ 's64 (lir-vreg 1) (lir-vreg 0) (lir-vreg 2) #f)))
(check-equal? (inst-info-uses add-info) '(0 2))
(check-equal? (inst-info-defs add-info) '(1))
(check-true (info-pure? add-info))

(define store-info
  (analyze-instr (lir-store 's64 (lir-vreg 0) (lir-vreg 1) 8 #f)))
(check-equal? (inst-info-uses store-info) '(0 1))
(check-true (info-writes-memory? store-info))
(check-false (info-reads-memory? store-info))

(define copy-info
  (analyze-instr (lir-copy-bytes (lir-vreg 0) (lir-vreg 1) 16 #f)))
(check-equal? (inst-info-uses copy-info) '(0 1))
(check-true (info-reads-memory? copy-info))
(check-true (info-writes-memory? copy-info))

(define call-args
  (vector
   (lir-call-arg-raw (lir-vreg 0) 's64 8 8 0)
   (lir-call-arg-aggregate (lir-vreg 1) (struct-type (type-id (binding-id (datum->module-path '(app)) 'runtime 'S)))
                           16 8 1)))
(define call-info
  (analyze-instr
   (lir-call (lir-vreg 4) "callee" call-args (lir-vreg 3) #f)))
(check-equal? (inst-info-uses call-info) '(0 1 3))
(check-equal? (inst-info-defs call-info) '(4))
(check-true (info-call? call-info))
(check-true (info-clobbers-all? call-info))
(check-true (info-reads-memory? call-info))
(check-true (info-writes-memory? call-info))

(define call-ptr-info
  (analyze-instr
   (lir-call-ptr (lir-vreg 2)
                 (lir-vreg 5)
                 (rt-signature (vector 's64) 's64)
                 (vector (lir-call-arg-raw (lir-vreg 0) 's64 8 8 0))
                 #f #f)))
(check-equal? (inst-info-uses call-ptr-info) '(0 5))
(check-equal? (inst-info-defs call-ptr-info) '(2))

(define tail-info
  (analyze-term
   (term-tailcall "callee"
                  (vector (lir-call-arg-raw (lir-vreg 0) 's64 8 8 0))
                  #f #f)))
(check-equal? (inst-info-uses tail-info) '(0))
(check-true (info-call? tail-info))
(check-true (info-clobbers-all? tail-info))

;; asm analyzer: in/out/temp/fixed, clique, pinned temp map, conservative barrier
(define asm-desc
  (lir-asm-descriptor
   (vector
    (lir-asm-in (lir-vreg 0) 'a 'b64)
    (lir-asm-out (lir-vreg 0) 'o 'b64)
    (lir-asm-temp (lir-vreg 1) 't 'b64))
   (vector (lir-asm-fixed (lir-vreg 1) 'x5))
   '()
   (vector (lir-asm-instr 'add #(t a 1) #f)
           (lir-asm-instr 'add #(o t 0) #f))))
(define asm-info (analyze-instr (lir-asm asm-desc #f)))
(check-equal? (inst-info-uses asm-info) '(0))
(check-equal? (inst-info-defs asm-info) '(0 1))
(check-equal? (inst-info-all-vregs asm-info) '(0 1))
(check-true (inst-info-clique? asm-info))
(check-equal? (hash-ref (inst-info-fixed-map asm-info) 1) 't0)
(check-true (info-asm? asm-info))
(check-true (info-barrier? asm-info))
(check-true (info-reads-memory? asm-info))
(check-true (info-writes-memory? asm-info))

;; asm analysis rejects bad directions/effects
(define (asm-desc-fails? desc)
  (define-values (out diags)
    (run-rt-pass (lambda () (analyze-asm-desc desc))))
  (and (not out) (pair? diags)))

(check-true
 (asm-desc-fails?
  (lir-asm-descriptor
   (vector (lir-asm-temp (lir-vreg 0) 't 'b64))
   (vector)
   '()
   (vector (lir-asm-instr 'add #(x t 1) #f))))) ; reads temp before write, x unknown

(check-true
 (asm-desc-fails?
  (lir-asm-descriptor
   (vector (lir-asm-out (lir-vreg 0) 'o 'b64))
   (vector)
   '()
   (vector (lir-asm-instr 'addi #(19 o 0) #f))))) ; uses unknown name 19? valid imm, o write only

(check-true
 (asm-desc-fails?
  (lir-asm-descriptor
   (vector (lir-asm-out (lir-vreg 0) 'o 'b64))
   (vector)
   '()
   (vector (lir-asm-instr 'addi #(o o 1) #f))))) ; out read before written

(check-true
 (asm-desc-fails?
  (lir-asm-descriptor
   (vector (lir-asm-in (lir-vreg 0) 'a 'b64))
   (vector)
   '()
   (vector (lir-asm-instr 'lb #(a a 0) #f))))) ; memory-read not declared

;; ---------------------------------------------------------------------------
;; liveness: diamond, barriers, call-live

(define diamond-fn
  (lir-function 'diamond 0 's64 2 #() #f (vector
                 (lir-block 'entry
                            (vector (lir-const (lir-vreg 0) 1 #f))
                            (term-branch 'bne (lir-vreg 0) (lir-imm 0)
                                         'then 'else #f))
                 (lir-block 'then
                            (vector (lir-const (lir-vreg 1) 2 #f))
                            (term-jump 'join #f))
                 (lir-block 'else
                            (vector (lir-const (lir-vreg 1) 3 #f))
                            (term-jump 'join #f))
                 (lir-block 'join
                            (vector)
                            (term-ret (lir-vreg 1) #f))) #f))
(define diamond-liveness (analyze-liveness diamond-fn))
(define (blk-idx lv lbl) (liveness-block-index lv lbl))
(check-true (bitset-empty? (liveness-entry-live-in diamond-liveness)))
(define join-i (blk-idx diamond-liveness 'join))
(check-equal? (bitset-members (liveness-block-live-in diamond-liveness join-i))
              '(1))
(check-equal? (liveness-successors diamond-liveness (blk-idx diamond-liveness 'entry))
              (list (blk-idx diamond-liveness 'then)
                    (blk-idx diamond-liveness 'else)))

(define call-live-fn
  (lir-function 'caller 0 's64 4 #() #f (vector
                 (lir-block 'entry
                            (vector
                             (lir-const (lir-vreg 0) 10 #f)
                             (lir-const (lir-vreg 1) 20 #f)
                             (lir-call (lir-vreg 2) "callee"
                                       (vector
                                        (lir-call-arg-raw (lir-vreg 0) 's64 8 8 0))
                                       #f #f)
                             (lir-binop '+ 's64 (lir-vreg 3)
                                        (lir-vreg 0) (lir-vreg 1) #f))
                            (term-ret (lir-vreg 3) #f))) #f))
(define cl-liveness (analyze-liveness call-live-fn))
(check-equal? (bitset-members (liveness-call-live-bitset cl-liveness 0 2))
              '(0 1))

;; barrier call-live on the same function: call has clobber-all effect
(define cl-info (liveness-item-info cl-liveness 0 2))
(check-true (info-clobbers-all? cl-info))

(printf "tests/backend/rt-backend-foundation: ok\n")
