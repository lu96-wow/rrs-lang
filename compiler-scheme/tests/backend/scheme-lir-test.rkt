#lang racket/base

;; Host unit tests for S2 scheme LIR pipeline: lowering, analyzer, liveness,
;; pre-frame home/safepoint planning, optimizer, metadata.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/vector
         "../../abi/scheme.rkt"
         "../../frontend/reader.rkt"
         "../../../compiler/macro/expand-program.rkt"
         "../../../compiler/macro/model.rkt"
         (only-in "../../lang/scheme/frontend.rkt" parse-scheme-program)
         (prefix-in core: "../../backend/scheme/lower.rkt")
         (prefix-in lir: "../../backend/scheme/lir.rkt")
         (prefix-in ll: "../../backend/scheme/lower-lir.rkt")
         (prefix-in ana: "../../backend/scheme/analyzer.rkt")
         (prefix-in lv: "../../backend/scheme/liveness.rkt")
         (prefix-in pf: "../../backend/scheme/pre-frame.rkt")
         (prefix-in opt: "../../backend/scheme/optimize.rkt")
         (prefix-in bc: "../../backend/scheme/compile.rkt")
         (prefix-in asm: "../../backend/rv64/asm.rkt"))

(define (parse-src src)
  ;; Unit tests target user-module IR shapes; keep only the surface syntax
  ;; default module (do not pull in the control runtime module).
  (define mp (expand-program
              (read-program-string
               src '<scheme-lir-test>
               #:default-paths (list (first default-module-file-paths)))))
  (parse-scheme-program (macro-program-modules mp) #f))

(define (lir-of src)
  (ll:lower-scheme-lir-program (core:lower-scheme-program (parse-src src))))

(define (pipeline-plans lir-program)
  (define optimized (opt:optimize-scheme-program lir-program))
  (for/hash ([fn (in-vector (lir:sl-program-functions optimized))])
    (define id (lir:sl-function-id fn))
    (values id (pf:build-scheme-pre-frame-plan fn (lv:analyze-liveness fn)))))

(define (all-instrs-of-fn fn)
  (append*
   (for/list ([b (in-vector (lir:sl-function-blocks fn))])
     (vector->list (lir:sl-block-instrs b)))))

(define (all-items-of-fn fn)
  (append*
   (for/list ([b (in-vector (lir:sl-function-blocks fn))])
     (append (vector->list (lir:sl-block-instrs b))
             (list (lir:sl-block-term b))))))

(define (first-fn p) (vector-ref (lir:sl-program-functions p) 0))
(define (all-program-items p)
  (append*
   (for/list ([f (in-vector (lir:sl-program-functions p))])
     (all-items-of-fn f))))

;; ---------------------------------------------------------------------------
;; analyzer

(define v0 (lir:sl-vreg 0))
(define v1 (lir:sl-vreg 1))
(define v2 (lir:sl-vreg 2))

(define info-call
  (ana:analyze-sl-instr
   (lir:sl-call v2 v0 (vector v1) 7)))
(check-equal? (ana:sl-info-uses info-call) '(0 1))
(check-equal? (ana:sl-info-defs info-call) '(2))
(check-true (ana:sl-info-call? info-call))
(check-true (ana:sl-info-safepoint? info-call))
(check-true (ana:sl-info-clobbers-all? info-call))
(check-equal? (ana:sl-info-site info-call) 7)
(check-true (ana:sl-info-trap? info-call))

(define info-alloc
  (ana:analyze-sl-instr (lir:sl-box-alloc v1 v0 3)))
(check-true (ana:sl-info-alloc? info-alloc))
(check-true (ana:sl-info-safepoint? info-alloc))
(check-equal? (ana:sl-info-site info-alloc) 3)

(define info-prim
  (ana:analyze-sl-instr (lir:sl-prim '+ v2 (vector v0 v1))))
(check-true (ana:sl-info-trap? info-prim))
(check-false (ana:sl-info-pure? info-prim))

(define info-eq
  (ana:analyze-sl-instr (lir:sl-prim 'eq? v2 (vector v0 v1))))
(check-true (ana:sl-info-pure? info-eq))

;; ---------------------------------------------------------------------------
;; liveness + pre-frame planning on a small manual function

(define simple-fn
  (lir:sl-function
   'simple 1 0 4
   (vector
    (lir:sl-block
     'entry
     (vector
      (lir:sl-param (lir:sl-vreg 0) 0)
      (lir:sl-const (lir:sl-vreg 1) (scheme-make-fixnum 1))
      (lir:sl-const (lir:sl-vreg 2) (scheme-make-fixnum 2))
      (lir:sl-prim '+ (lir:sl-vreg 3)
                   (vector (lir:sl-vreg 1) (lir:sl-vreg 2))))
     (lir:sl-ret (lir:sl-vreg 3))))
   abi-code-desc-arity-normal 1))

(define simple-lv (lv:analyze-liveness simple-fn))
(check-equal? (lv:liveness-block-live-in simple-lv 0) 0)
(check-true (lv:bitset-member? (lv:liveness-item-live-out simple-lv 0 1) 1))
(check-true (lv:bitset-member? (lv:liveness-item-live-out simple-lv 0 2) 2))
(check-false (lv:bitset-member? (lv:liveness-item-live-out simple-lv 0 4) 0))
(define simple-plan (pf:build-scheme-pre-frame-plan simple-fn simple-lv))
(check-equal? (lir:sl-function-nparams
               (pf:scheme-pre-frame-plan-function simple-plan))
              1)
(check-equal? (hash-count (pf:scheme-pre-frame-plan-site-map simple-plan)) 0)
(for ([c (in-vector (pf:scheme-pre-frame-plan-slot-classes simple-plan))])
  (check-eq? c 'value))

;; ---------------------------------------------------------------------------
;; safepoint site table (alloc + call live slots/save slots)

(define safepoint-fn
  (lir:sl-function
   'sp 1 0 7
   (vector
    (lir:sl-block
     'entry
     (vector
      (lir:sl-param (lir:sl-vreg 0) 0)
      (lir:sl-const (lir:sl-vreg 1) (scheme-make-fixnum 1)) ; callee
      (lir:sl-const (lir:sl-vreg 2) (scheme-make-fixnum 2)) ; live value
      (lir:sl-box-alloc (lir:sl-vreg 3) (lir:sl-vreg 2) 0)
      (lir:sl-call (lir:sl-vreg 4) (lir:sl-vreg 1)
                   (vector (lir:sl-vreg 2)) 1)
      (lir:sl-prim '+ (lir:sl-vreg 5)
                   (vector (lir:sl-vreg 3) (lir:sl-vreg 4))))
     (lir:sl-ret (lir:sl-vreg 5))))
   abi-code-desc-arity-normal 1))

(define sp-lv (lv:analyze-liveness safepoint-fn))
(define sp-plan (pf:build-scheme-pre-frame-plan safepoint-fn sp-lv))
(define site-map (pf:scheme-pre-frame-plan-site-map sp-plan))
(check-equal? (sort (hash-keys site-map) <) '(0 1))
(define site0 (hash-ref site-map 0))
(define site1 (hash-ref site-map 1))
(check-eq? (pf:sl-site-info-kind site0) 'alloc)
(check-eq? (pf:sl-site-info-kind site1) 'call)
;; Safepoint-live values are forced to preplanned slot homes, so save maps are
;; empty and every live value's slot appears directly in the site live mask.
(check-equal? (pf:sl-site-info-save-map site0) '())
(check-equal? (pf:sl-site-info-save-map site1) '())
(check-true (pair? (pf:sl-site-info-live-slots site0)))
(check-true (pair? (pf:sl-site-info-live-slots site1)))
(define sp-slot2 (pf:scheme-pre-frame-home-slot-id sp-plan 2))
(define sp-slot3 (pf:scheme-pre-frame-home-slot-id sp-plan 3))
(check-true (and (member sp-slot2 (pf:sl-site-info-live-slots site0)) #t))
(check-true (and (member sp-slot3 (pf:sl-site-info-live-slots site1)) #t))
(define sp-mark-slot (+ 1 abi-frame-mark-slot-delta))
(check-true (and (member sp-mark-slot (pf:sl-site-info-live-slots site0)) #t))
(check-true (and (member sp-mark-slot (pf:sl-site-info-live-slots site1)) #t))

;; ---------------------------------------------------------------------------
;; high register pressure -> spills + caller-save slots

(define pressure-n 24)
(define pressure-fn
  (lir:sl-function
   'pressure 1 0 (+ pressure-n 3)
   (let* ([const-instrs
           (for/vector ([i (in-range pressure-n)])
             (lir:sl-const (lir:sl-vreg i) (scheme-make-fixnum i)))]
          [call (lir:sl-call (lir:sl-vreg pressure-n)
                             (lir:sl-vreg 0)
                             (vector) 0)]
          [uses (for/vector ([i (in-range 1 pressure-n)])
                  (lir:sl-vreg i))]
          [sum (lir:sl-prim '+ (lir:sl-vreg (add1 pressure-n)) uses)]
          [ret (lir:sl-ret (lir:sl-vreg (add1 pressure-n)))])
     (vector
      (lir:sl-block
       'entry
       (vector-append const-instrs (vector call sum))
       ret)))
   abi-code-desc-arity-normal 1))
(define p-lv (lv:analyze-liveness pressure-fn))
(define p-plan (pf:build-scheme-pre-frame-plan pressure-fn p-lv))
(check-true (> (pf:scheme-pre-frame-plan-slot-count p-plan)
               (lir:sl-function-nparams pressure-fn)))
(define p-site (hash-ref (pf:scheme-pre-frame-plan-site-map p-plan) 0))
(check-true (> (length (pf:sl-site-info-live-slots p-site)) 0))
(check-equal? (pf:sl-site-info-save-map p-site) '())
;; every value live across the call has a forced slot in the site live set
(for ([vid (in-list (pf:scheme-pre-frame-plan-forced-slot-ids p-plan))])
  (define slot (pf:scheme-pre-frame-home-slot-id p-plan vid))
  (check-true (and (member slot (pf:sl-site-info-live-slots p-site)) #t)))

;; ---------------------------------------------------------------------------
;; optimizer rules

(define (folded-source src)
  (opt:optimize-scheme-program (lir-of src)))

;; constant fold (+ 10 32) -> 337
(define opt-fold (first-fn (folded-source
                            "(module (app) scheme (define (main) (+ 10 32)) (provide main))")))
(define fold-items (all-items-of-fn opt-fold))
(check-false (for/or ([i (in-list fold-items)])
               (and (lir:sl-prim? i) (eq? (lir:sl-prim-op i) '+))))
(check-true (for/or ([i (in-list fold-items)])
              (or (and (lir:sl-const? i) (= (lir:sl-const-value i) 337))
                  (and (lir:sl-ret? i)
                       (lir:sl-imm? (lir:sl-ret-value i))
                       (= (lir:sl-imm-value (lir:sl-ret-value i)) 337)))))

;; overflow case is not folded (trap preserved)
(define opt-ovf (first-fn (folded-source
                           "(module (app) scheme
                              (define (main) (+ 1152921504606846975 1))
                              (provide main))")))
(check-true (for/or ([i (in-list (all-items-of-fn opt-ovf))])
              (and (lir:sl-prim? i) (eq? (lir:sl-prim-op i) '+))))

;; constant branch folding + unreachable pruning
(define before-branch (first-fn (lir-of
                                 "(module (app) scheme
                                    (define (main) (if #f 1 2))
                                    (provide main))")))
(define opt-branch (first-fn (folded-source
                              "(module (app) scheme
                                 (define (main) (if #f 1 2))
                                 (provide main))")))
(check-true (for/or ([item (in-list (all-items-of-fn before-branch))])
              (lir:sl-branch? item)))
(check-false (for/or ([item (in-list (all-items-of-fn opt-branch))])
               (lir:sl-branch? item)))
(check-true (< (vector-length (lir:sl-function-blocks opt-branch))
               (vector-length (lir:sl-function-blocks before-branch))))

;; dead pure def elimination: unused 99 constant removed
(define opt-dead (first-fn (folded-source
                            "(module (app) scheme
                               (define (main) (begin 99 42))
                               (provide main))")))
(check-false (for/or ([i (in-list (all-items-of-fn opt-dead))])
               (and (lir:sl-const? i) (= (lir:sl-const-value i) 793)))) ; (99<<3)|1

;; closure-alloc -> direct call devirtualization (non-tail app)
(define opt-devirt (folded-source
                    "(module (app) scheme
                       (define (main) (+ 0 ((lambda (y) (+ y 1)) 41)))
                       (provide main))"))
(check-true (for/or ([i (in-list (all-program-items opt-devirt))])
              (and (lir:sl-call-direct? i)
                   (= (vector-length (lir:sl-call-direct-args i)) 2))))
(check-false
 (for/or ([fn (in-vector (lir:sl-program-functions opt-devirt))]
          #:unless (memq (lir:sl-function-id fn) '(sc_start sc_root_thunk))
          [i (in-list (all-items-of-fn fn))])
   (lir:sl-call? i)))

;; closure-alloc -> direct tailcall devirtualization
(define opt-devirt-tail (folded-source
                         "(module (app) scheme
                            (define (main) ((lambda (y) (+ y 1)) 41))
                            (provide main))"))
(check-true (for/or ([i (in-list (all-program-items opt-devirt-tail))])
              (and (lir:sl-tailcall-direct? i)
                   (= (vector-length (lir:sl-tailcall-direct-args i)) 2))))

;; ---------------------------------------------------------------------------
;; pipeline determinism + emitted code-map metadata

(define prog-src
  "(module (app) scheme
     (define (helper x) (+ x 1))
     (define (main) (let ((p (cons 1 2))) (helper 41)))
     (provide main helper))")
(define plans1 (pipeline-plans (lir-of prog-src)))
(define plans2 (pipeline-plans (lir-of prog-src)))
(check-equal? plans1 plans2)

(define prog (parse-src prog-src))
(define asm1 (bc:compile-scheme-program/asm prog))
(define labels (asm:asm-program-defined-labels asm1))
(check-true (ormap (lambda (l)
                     (and (symbol? l)
                          (regexp-match? #rx"^sc_site_" (symbol->string l))))
                   labels))
(check-true (ormap (lambda (l)
                     (and (pair? l) (eq? (car l) 'live_mask)))
                   (asm:asm-program-rodata-labels asm1)))

(printf "tests/backend/scheme-lir: ok\n")
