#lang racket/base

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/string
         racket/list
         racket/set
         racket/vector
         "../../common/api.rkt"
         "../../common/diagnostics.rkt"
         "../../reader/rt.rkt"
         "../../macro/expand-program.rkt"
         "../../macro/model.rkt"
         "../../lang/rt/declare.rkt"
         "../../lang/rt/parse.rkt"
         "../../lang/rt/check.rkt"
         "../../lang/rt/optimize.rkt"
         "../../lang/rt/storage.rkt"
         "../../lang/rt/lower.rkt"
         "../../backend/rt/ir.rkt")

(define (lower-source src #:entry [entry '(app)])
  (define forms (read-program-string src '<lower-test>))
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

(define (lower-source-diags src #:entry [entry '(app)])
  (define forms (read-program-string src '<lower-test>))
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
  (lower-rt-program opt declared sp))

(define (function-named lir name)
  (or (for/first ([f (in-vector (lir-program-functions lir))]
                  #:when (equal? (lir-function-name f) name))
        f)
      (error 'test "missing lir function ~a" name)))

(define (check-lir-shape! lir)
  (define names (map lir-function-name
                     (vector->list (lir-program-functions lir))))
  (check-equal? (length names) (length (remove-duplicates names)))
  (for ([g (in-vector (lir-program-globals lir))])
    (check-true (location? (lir-global-loc g))))
  (for ([f (in-vector (lir-program-functions lir))])
    (check-true (location? (lir-function-loc f)))
    (for ([s (in-vector (lir-function-slots f))])
      (check-true (location? (lir-slot-loc s))))
    (define blocks (lir-function-blocks f))
    (check-true (> (vector-length blocks) 0))
    (define labels (map lir-block-label (vector->list blocks)))
    (check-equal? (length labels) (length (remove-duplicates labels)))
    (for ([b (in-vector blocks)])
      (check-true (lir-terminator? (lir-block-term b)))
      (check-true (location? (lir-terminator-loc (lir-block-term b))))
      (for ([ins (in-vector (lir-block-instrs b))])
        (check-true (lir-instruction? ins))
        (check-true (location? (lir-instruction-loc ins))))))
  (check-equal? (lir-program-entry lir) "%rt-start")
  (check-true (for/or ([f (in-vector (lir-program-functions lir))])
                (equal? (lir-function-name f) "%rt-start"))))

;; ---------------------------------------------------------------------------
;; scalar/control/global/call lowering + module init and %rt-start

(define-values (lir1 declared1 typed1)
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

(check-lir-shape! lir1)
(check-equal? (vector-length (lir-program-globals lir1)) 2)
(check-equal? (lir-global-label (vector-ref (lir-program-globals lir1) 0))
              "rt_global_rel_app__runtime__g0")
(check-equal? (lir-global-label (vector-ref (lir-program-globals lir1) 1))
              "rt_global_rel_app__runtime__g1")
(check-equal? (lir-global-section (vector-ref (lir-program-globals lir1) 0)) 'bss)
;; g1 folded to constant 3 by optimize and can be statically materialized.
(define g1-1 (vector-ref (lir-program-globals lir1) 1))
(check-equal? (lir-global-section g1-1) 'data)
(check-equal? (lir-global-init-kind g1-1) 'static-bytes)
(check-equal? (lir-global-init g1-1) '(bytes 3 0 0 0 0 0 0 0))
(check-false (for/or ([f (in-vector (lir-program-functions lir1))])
               (string-contains? (lir-function-name f) "__ginit_")))
(check-true (for/or ([f (in-vector (lir-program-functions lir1))])
              (equal? (lir-function-name f) "rt_module_init_rel_app")))
(define main1 (function-named lir1 "rt_fn_rel_app__runtime__main"))
(check-true (> (vector-length (lir-function-blocks main1)) 3))
(check-true (for/or ([f (in-vector (lir-program-functions lir1))]
                     #:when (equal? (lir-function-name f)
                                    "rt_fn_rel_app__runtime__main"))
              (for/or ([b (in-vector (lir-function-blocks f))])
                (for/or ([ins (in-vector (lir-block-instrs b))])
                  (lir-call? ins)))))

;; ---------------------------------------------------------------------------
;; aggregate construction, place/index/deref, memory and casts

(define-values (lir2 _d2 _t2)
  (lower-source
   "(module (app) rt
      (struct Pair ((b64 a) (b8 b)))
      (layout-struct Box (size 24) (align 8) ((b8 flag 0) (b64 val 8)))
      (define (widen (s32 z)) s64 (sext s64 (truncate s16 z)))
      (define (main) b64
        (let (((Pair p) (make Pair (a 7) (b 9)))
              (((array b64 3) arr) (array-of b64 1 2 3))
              (((ptr b64) pv) (addr-of (field-ref p a)))
              ((b8 x) (truncate b8 255))
              ((b16 y) (zext b16 x))
              ((s32 z) (sext s32 (truncate s8 -1))))
          (begin
            (set! (deref pv) (index-ref arr 1))
            (store b64 pv 0 (+ (field-ref p a) (load b64 pv 0)))
            (let (((Box zz) (make-zero Box)))
              (+ (field-ref p a)
                 (load b64 (ptr-add pv 0) 0)
                 (offsetof Box val)
                 (sizeof Pair)
                 (array-bytes (array b64 3))
                 (sext b64 z))))))
      (entry main))"))
(check-lir-shape! lir2)
(check-true
 (for/or ([f (in-vector (lir-program-functions lir2))])
   (for/or ([b (in-vector (lir-function-blocks f))])
     (for/or ([ins (in-vector (lir-block-instrs b))])
       (and (lir-cast? ins) (eq? (lir-cast-op ins) 'sext))))))

;; ---------------------------------------------------------------------------
;; aggregate call / sret, lambda-ptr, tailcall-free calls

(define-values (lir3 _d3 _t3)
  (lower-source
   "(module (app) rt
      (struct S ((b64 a) (b64 b)))
      (define (mk (b64 x)) S (make S (a x) (b (+ x 1))))
      (define (sum (S s)) b64 (+ (field-ref s a) (field-ref s b)))
      (define (recv (bool b)) b64 (if b 10 20))
      (lambda-ptr recvptr recv)
      (define (main) b64
        (+ (sum (mk 4))
           (cond
             [(= 1 2) 99]
             [#t => recvptr]
             [else 0])))
      (entry main))"))
(check-lir-shape! lir3)
(define mk3 (function-named lir3 "rt_fn_rel_app__runtime__mk"))
(check-true (lir-function-sret-param? mk3))
(define main3 (function-named lir3 "rt_fn_rel_app__runtime__main"))
(check-true (for/or ([b (in-vector (lir-function-blocks main3))])
              (for/or ([ins (in-vector (lir-block-instrs b))])
                (and (lir-call? ins)
                     (equal? (lir-call-callee ins)
                             "rt_fn_rel_app__runtime__mk")
                     (lir-call-sret ins) #t))))
(check-true (for/or ([b (in-vector (lir-function-blocks main3))])
              (for/or ([ins (in-vector (lir-block-instrs b))])
                (and (lir-call? ins)
                     (equal? (lir-call-callee ins)
                             "rt_fn_rel_app__runtime__sum")
                     (not (lir-call-sret ins))))))
(check-true (for/or ([f (in-vector (lir-program-functions lir3))]
                     #:when (equal? (lir-function-name f)
                                    "rt_fn_rel_app__runtime__main"))
              (for/or ([b (in-vector (lir-function-blocks f))])
                (for/or ([ins (in-vector (lir-block-instrs b))])
                  (lir-call-ptr? ins)))))

;; ---------------------------------------------------------------------------
;; inline asm lowering keeps bindings/fixed/effects/raw instrs

(define-values (lir4 _d4 _t4)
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
(check-lir-shape! lir4)
(define main4 (function-named lir4 "rt_fn_rel_app__runtime__main"))
(check-true (for/or ([b (in-vector (lir-function-blocks main4))])
              (for/or ([ins (in-vector (lir-block-instrs b))])
                (and (lir-asm? ins)
                     (= (vector-length
                         (lir-asm-descriptor-bindings
                          (lir-asm-desc ins)))
                        3)
                     (= (vector-length
                         (lir-asm-descriptor-fixed
                          (lir-asm-desc ins)))
                        1)
                     (= (vector-length
                         (lir-asm-descriptor-instrs
                          (lir-asm-desc ins)))
                        2)))))

;; ---------------------------------------------------------------------------
;; constant test pruning / dead branch lowering

(define-values (lir5 _d5 _t5)
  (lower-source
   "(module (app) rt
      (define (main) b64 (if #f (/ 1 0) 7))
      (entry main))"))
(check-lir-shape! lir5)
(define main5 (function-named lir5 "rt_fn_rel_app__runtime__main"))
(check-equal? (vector-length (lir-function-blocks main5)) 1)
(check-true
 (for/or ([b (in-vector (lir-function-blocks main5))])
   (for/or ([ins (in-vector (lir-block-instrs b))])
     (and (lir-const? ins) (= (lir-const-value ins) 7)))))

;; ---------------------------------------------------------------------------
;; tail-position calls become tailcall/tailcall-ptr

(define-values (lir6 _d6 _t6)
  (lower-source
   "(module (app) rt
      (define (g (s64 x)) s64 (return x))
      (define (f (s64 x)) s64 (return (g x)))
      (define (h (s64 x)) s64 (return (lambda-ptr-call fp x)))
      (lambda-ptr fp g)
      (define (main) s64
        (if (= 1 1) (return (f 1)) (return (h 2))))
      (entry main))"))
(check-lir-shape! lir6)
(define (function-has-term? lir name pred)
  (define f (function-named lir name))
  (for/or ([b (in-vector (lir-function-blocks f))])
    (pred (lir-block-term b))))
(check-true
 (function-has-term? lir6 "rt_fn_rel_app__runtime__f" term-tailcall?))
(check-true
 (function-has-term? lir6 "rt_fn_rel_app__runtime__h" term-tailcall-ptr?))
(define main6 (function-named lir6 "rt_fn_rel_app__runtime__main"))
;; Both arms of the tail if lower to tail calls; main has no final ret.
(check-true
 (for/or ([b (in-vector (lir-function-blocks main6))])
   (term-tailcall? (lir-block-term b))))
(check-false
 (for/or ([b (in-vector (lir-function-blocks main6))])
   (term-ret? (lir-block-term b))))


;; constant reachable division by zero is diagnosed during lowering; the
;; untaken branch above remains legal because it is never lowered.
(define-values (lir-divzero divzero-diags)
  (lower-source-diags
   "(module (app) rt
      (define (main) b64 (/ 4 0))
      (entry main))"))
(check-false lir-divzero)
(check-true (pair? divzero-diags))
(check-true (srcloc? (diagnostic-srcloc (car divzero-diags))))

(printf "tests/lang/rt-lower: ok\n")
