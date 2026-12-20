#lang racket/base

;; Inline asm: lower -> verify -> liveness/interference -> allocate ->
;; materialize -> emit.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../compiler/common/diagnostic.rkt"
         "../../compiler/backend/api.rkt"
         "../../frontend/datum.rkt"
         "../../frontend/lower.rkt")

(define b32 '(bnum 32 #t))
(define b8 '(bnum 8 #f))
(define uart-type '(ptr b8))
(define void 'void)

(define (lit t n) (ast-literal #f t n))
(define (varref t k) (ast-var #f t k))
(define (ret t v) (ast-return #f t v))
(define (begin-e t es) (ast-begin #f t es))
(define (asm-e t bind fixed effects instrs)
  (ast-asm #f t bind fixed effects instrs))

(define empty-plan (make-storage-plan '() '() '() '()))
(define empty-decls (make-rt-declarations 'm '() '()))

(define (lower tf [plan empty-plan] [decls empty-decls])
  (lower-fun tf plan decls))

(define (asm-instr fun)
  (findf core-asm? (core-fun-instrs fun)))

(define (check-clean fun diags [decls empty-decls])
  (check-equal? diags '())
  (check-equal? (verify-core (make-core-module 'm '() (list fun))) '()))

;; ---------------------------------------------------------------------------
;; temp creates asm-local vregs; raw instructions become native data

(define uart-tf
  (make-typed-fun 'main "main" '() void
                  (asm-e void
                         (list (list 'uart 'temp #f uart-type)
                               (list 'ch 'temp #f b8))
                         '()
                         '(:memory-write)
                         (list (list '(li uart #x10000000) #f)
                               (list '(li ch 65) #f)
                               (list '(sb 0 uart ch) #f)))
                  #f))

(define-values (uart-core uart-diags) (lower uart-tf))
(check-clean uart-core uart-diags)
(check-equal? (map core-vreg-kind (core-fun-vregs uart-core)) '(asm asm))
(define uart-asm (asm-instr uart-core))
(check-true (core-asm? uart-asm))
(check-equal? (core-asm-bind uart-asm)
              '((uart 0 temp) (ch 1 temp)))
;; temps are defined inside the asm, so nothing is live-in
(check-equal? (core-asm-reads uart-asm) '())
(check-equal? (core-asm-writes uart-asm) '(0 1))
(check-equal? (core-asm-effects uart-asm) '(:memory-write))
(check-equal? (core-asm-raw-instrs uart-asm)
              '((li uart 268435456) (li ch 65) (sb 0 uart ch)))

;; ---------------------------------------------------------------------------
;; in/out/inout reuses the variable's vreg; no boundary mov

(define reuse-tf
  (make-typed-fun 'inc "inc" '() b32
                  (ast-let #f b32
                           (list (make-let-binding 'x b32 (lit b32 5)))
                           (ret b32
                                (asm-e b32
                                       (list (list 'a 'inout 'x b32))
                                       '()
                                       '()
                                       (list (list '(addi a a 1) #f)))))
                  #f))
(define reuse-plan
  (make-storage-plan
   (list (make-plan-vreg 0 'x b32 'local "x"))
   '() '() '()))
(define-values (reuse-core reuse-diags) (lower reuse-tf reuse-plan))
(check-clean reuse-core reuse-diags)
(check-equal? (length (core-fun-vregs reuse-core)) 1)
(define reuse-asm (asm-instr reuse-core))
(check-equal? (core-asm-bind reuse-asm) '((a 0 inout)))
(check-equal? (core-asm-reads reuse-asm) '(0))
(check-equal? (core-asm-writes reuse-asm) '(0))
;; the asm result is the original variable vreg, not a fresh temp
(check-equal? (core-instr-op
               (core-block-term (car (core-fun-blocks reuse-core))))
              'ret)
(check-equal? (list-ref (core-instr-args
                        (core-block-term (car (core-fun-blocks reuse-core))))
                       0)
              (core-v 0))

;; ---------------------------------------------------------------------------
;; fixed-reg precolours a temp and constrains allocation

(define fixed-tf
  (make-typed-fun 'fixed "fixed" '() b32
                  (begin-e b32
                           (list (asm-e void
                                        (list (list 'u 'temp #f b32))
                                        (list (list 'u 'x31))
                                        '()
                                        (list (list '(li u 65) #f)))
                                 (ret b32 (lit b32 7))))
                  #f))
(define-values (fixed-core fixed-diags) (lower fixed-tf))
(check-clean fixed-core fixed-diags)
(define fixed-asm (asm-instr fixed-core))
(check-equal? (core-asm-fixed fixed-asm) '((0 x31)))
(define fixed-live (liveness fixed-core (build-cfg fixed-core)))
(check-equal? (verify-live-info fixed-core (build-cfg fixed-core) fixed-live) '())
(define fixed-problem (interference fixed-core (build-cfg fixed-core) fixed-live (compute-weights fixed-core (build-cfg fixed-core) fixed-live)))
(check-equal? (ra-problem-fixed fixed-problem) '((0 x31)))
(check-equal? (ra-problem-unspillable fixed-problem) '(0))
(check-equal? (ra-problem-spillable fixed-problem) '())
(define-values (fixed-alloc fixed-alloc-diags) (allocate fixed-problem))
(check-equal? fixed-alloc-diags '())
(check-not-false (member '(0 x31) (allocation-colors fixed-alloc)))
(define fixed-spill (spill-slots fixed-core (build-cfg fixed-core) fixed-alloc fixed-live '()))
(define fixed-final (materialize-fallback-fun fixed-core (build-cfg fixed-core) fixed-live fixed-alloc fixed-spill))
(check-true (final-fun-no-vregs? fixed-final))
(check-equal? (verify-final fixed-final) '())
(define fixed-final-asm (asm-instr fixed-final))
(check-equal? (core-asm-raw-instrs fixed-final-asm) '((li x31 65)))
(check-false (core-asm-field fixed-final-asm 'bind))
(define fixed-module (make-core-module 'm '() (list fixed-final)))
(define fixed-emitted
  (asm-items (emit-module fixed-module (frame-module fixed-module))))
(check-not-false (member (asm-raw '(li x31 65) #f) fixed-emitted))

;; ---------------------------------------------------------------------------
;; asm-local clique: two temps interfere even when dead afterwards

(define clique-tf
  (make-typed-fun 'clique "clique" '() void
                  (asm-e void
                         (list (list 'a 'temp #f b32)
                               (list 'b 'temp #f b32))
                         '()
                         '()
                         (list (list '(li a 1) #f)
                               (list '(addi b a 1) #f)))
                  #f))
(define-values (clique-core clique-diags) (lower clique-tf))
(check-clean clique-core clique-diags)
(define clique-live (liveness clique-core (build-cfg clique-core)))
(define clique-problem (interference clique-core (build-cfg clique-core) clique-live (compute-weights clique-core (build-cfg clique-core) clique-live)))
(check-equal? (ra-problem-adj clique-problem) '((1) (0)))
(check-equal? (ra-problem-spillable clique-problem) '(0 1))

;; ---------------------------------------------------------------------------
;; spilled asm vregs get distinct scratch registers and slot traffic

(define spill-asm
  (list 'asm #f
        (list 'bind (list (list 'a 0 'temp)
                          (list 'b 1 'temp)))
        (list 'fixed '())
        (list 'effects '())
        (list 'reads '())
        (list 'writes '(0 1))
        (list 'instrs (list (list '(li a 0) #f)
                            (list '(li b 1) #f)
                            (list '(addi a b 1) #f)))))
(define spill-fun
  (make-core-fun 'spill 'spill '() void
                 (list (make-core-vreg 0 b32 'asm "a" #f)
                       (make-core-vreg 1 b32 'asm "b" #f))
                 '() 'entry
                 (list (make-core-block 'entry (list spill-asm)
                                        (core-instr 'ret #f #f) #f))
                 #f))
(check-equal? (verify-core (make-core-module 'm '() (list spill-fun))) '())
(define spill-live (liveness spill-fun (build-cfg spill-fun)))
(define spill-alloc
  (make-allocation '() '(0 1) '()
                   '((k 16) (nodes 2) (colored 0) (spilled 2))))
(define spill-map (spill-slots spill-fun (build-cfg spill-fun) spill-alloc spill-live '()))
(define spill-final (materialize-fallback-fun spill-fun (build-cfg spill-fun) spill-live spill-alloc spill-map))
(check-true (final-fun-no-vregs? spill-final))
(check-equal? (verify-final spill-final) '())
(define spill-final-asm (asm-instr spill-final))
(check-equal? (core-asm-raw-instrs spill-final-asm)
              '((li x5 0) (li x6 1) (addi x5 x6 1)))
(define spill-instrs (core-fun-instrs spill-final))
(check-not-false (member (core-instr 'load #f b32 (core-p 'x5)
                                    (core-s 0) (core-i 0))
                    spill-instrs))
(check-not-false (member (core-instr 'load #f b32 (core-p 'x6)
                                    (core-s 1) (core-i 0))
                    spill-instrs))
(check-not-false (member (core-instr 'store #f b32 (core-s 0) (core-i 0)
                                    (core-p 'x5))
                    spill-instrs))
(check-not-false (member (core-instr 'store #f b32 (core-s 1) (core-i 0)
                                    (core-p 'x6))
                    spill-instrs))

;; ---------------------------------------------------------------------------
;; an asm-bound vreg is not rematerialized even if it is const-defined

(define asm-in-asm
  (list 'asm #f
        (list 'bind (list (list 'a 0 'in)
                          (list 't 1 'temp)))
        (list 'fixed '())
        (list 'effects '())
        (list 'reads '(0))
        (list 'writes '(1))
        (list 'instrs (list (list '(addi t a 0) #f)))))
(define asm-in-fun
  (make-core-fun 'asmin 'asmin '() void
                 (list (make-core-vreg 0 b32 'local "c" #f)
                       (make-core-vreg 1 b32 'asm "t" #f))
                 '() 'entry
                 (list (make-core-block 'entry
                                        (list (core-instr 'const #f (core-v 0) (core-i 7))
                                              asm-in-asm)
                                        (core-instr 'ret #f #f)
                                        #f))
                 #f))
(check-equal? (verify-core (make-core-module 'm '() (list asm-in-fun))) '())
(define asm-in-live (liveness asm-in-fun (build-cfg asm-in-fun)))
(define asm-in-alloc
  (make-allocation '((1 x8)) '(0) '()
                   '((k 16) (nodes 2) (colored 1) (spilled 1))))
(define asm-in-map (spill-slots asm-in-fun (build-cfg asm-in-fun) asm-in-alloc asm-in-live '()))
(check-equal? (spill-map-remat asm-in-map) '())
(check-not-false (spill-map-slot-of asm-in-map 0))
(define asm-in-final
  (materialize-fallback-fun asm-in-fun (build-cfg asm-in-fun) asm-in-live asm-in-alloc asm-in-map))
(check-equal? (verify-final asm-in-final) '())
(check-not-false
 (member (core-instr 'load #f b32 (core-p 'x5) (core-s 0) (core-i 0))
         (core-fun-instrs asm-in-final)))
(define asm-in-final-asm (asm-instr asm-in-final))
(check-equal? (core-asm-raw-instrs asm-in-final-asm) '((addi x8 x5 0)))

;; ---------------------------------------------------------------------------
;; forced call-live nodes stay out of the asm interference branch

(define forced-asm
  (list 'asm #f
        (list 'bind (list (list 'a 1 'temp)))
        (list 'fixed '())
        (list 'effects '())
        (list 'reads '())
        (list 'writes '(1))
        (list 'instrs (list (list '(li a 2) #f)))))
(define forced-fun
  (make-core-fun 'forced 'forced '() b32
                 (list (make-core-vreg 0 b32 'local "live" #f)
                       (make-core-vreg 1 b32 'asm "a" #f)
                       (make-core-vreg 2 b32 'local "ret" #f))
                 '() 'entry
                 (list
                  (make-core-block
                   'entry
                   (list (core-instr 'const #f (core-v 0) (core-i 1))
                         (core-instr 'call #f (core-v 2) (core-c 'callee) 'ret0)
                         forced-asm)
                   (core-instr 'ret #f (core-v 0))
                   #f))
                 #f))
(check-equal? (verify-core (make-core-module 'm '() (list forced-fun))) '())
(define forced-live (liveness forced-fun (build-cfg forced-fun)))
(define forced-problem
  (interference forced-fun (build-cfg forced-fun) forced-live
                (compute-weights forced-fun (build-cfg forced-fun) forced-live)))
(check-equal? (ra-problem-forced forced-problem) '(0))
(check-equal? (ra-problem-adj forced-problem) '(() () ()))

;; ---------------------------------------------------------------------------
;; diagnostics

(define diag-decls
  (make-rt-declarations
   'm '()
   (list (make-global-decl 'x 'x b32))))
(define diag-plan
  (make-storage-plan
   (list (make-plan-vreg 0 'x b32 'local "x"))
   '() '() '()))

(define (diag-fun bind fixed effects instrs)
  (make-typed-fun 'd "d" '() void
                  (ast-let #f void
                           (list (make-let-binding 'x b32 (lit b32 0)))
                           (begin-e void
                                    (list (asm-e void bind fixed effects instrs)
                                          (ret void #f))))
                  #f))

(define (diag-messages bind fixed effects instrs)
  (define-values (_fun ds)
    (lower (diag-fun bind fixed effects instrs) diag-plan))
  (map diagnostic-msg ds))

(define (has-msg? msgs rx)
  (for/or ([m (in-list msgs)]) (regexp-match? rx m)))

(check-true
 (has-msg? (diag-messages (list (list 'y 'out 'x b32)) '() '() '())
           #rx"out binding is never written"))

(check-true
 (has-msg? (diag-messages (list (list 'a 'in 'x b32)) '()
                          '() (list (list '(addi a x0 0) #f)))
           #rx"in binding is written"))

(check-true
 (has-msg? (diag-messages (list (list 'a 'temp #f b32)) '()
                          '() (list (list '(addi x31 x0 0) #f)))
           #rx"physical register"))

(check-true
 (has-msg? (diag-messages (list (list 'a 'in 'x b32))
                          (list (list 'a 'x31))
                          '() '())
           #rx"only allowed on temp"))

(check-true
 (has-msg? (diag-messages (list (list 'a 'temp #f b32)
                                (list 'b 'temp #f b32))
                          (list (list 'a 'x31) (list 'b 'x31))
                          '() (list (list '(li a 0) #f)
                                    (list '(li b 0) #f)))
           #rx"duplicates a physical register"))

(check-true
 (has-msg? (diag-messages (list (list 'a 'temp #f uart-type))
                          '() '()
                          (list (list '(li a 0) #f)
                                (list '(sb 0 a a) #f)))
           #rx"effects do not cover"))

(check-true
 (has-msg? (diag-messages (list (list 'a 'temp #f b32)) '() '()
                          (list (list '(li z 1) #f)))
           #rx"not bound"))

(check-true
 (has-msg? (diag-messages (list (list 'a 'temp #f b32)) '() '()
                          (list (list '(li a 1) #f)
                                (list '(addi b a 1) #f)))
           #rx"not bound"))

(check-true
 (has-msg? (diag-messages (list (list 'a 'temp #f b32)) '() '()
                          (list (list '(addi b a 1) #f)
                                (list '(li a 1) #f)))
           #rx"temp is read before it is defined"))

(check-true
 (has-msg? (diag-messages (list (list 'a 'temp #f b32)) '() '()
                          (list (list '(li a 1) #f)
                                (list '(j done) #f)))
           #rx"control flow"))

;; fixed-reg may precolour any writable GPR, including ABI fixed roles.
(for ([preg (in-list '(x1 x2 x23 x24 x25 x26 x27))])
  (define-values (fun ds)
    (lower (diag-fun (list (list 'a 'temp #f b32))
                     (list (list 'a preg))
                     '()
                     (list (list '(li a 1) #f)))
           diag-plan))
  (check-equal? (map diagnostic-msg ds) '())
  (define a (findf core-asm? (core-fun-instrs fun)))
  (check-equal? (map cadr (core-asm-fixed a)) (list preg)))

;; ABI aliases are canonicalized before core IR.
(define-values (alias-fun alias-ds)
  (lower (diag-fun (list (list 'a 'temp #f b32))
                   (list (list 'a 's10))
                   '()
                   (list (list '(li a 1) #f)))
         diag-plan))
(check-equal? (map diagnostic-msg alias-ds) '())
(check-equal? (map cadr (core-asm-fixed (findf core-asm? (core-fun-instrs alias-fun))))
              '(x26))

;; x0 cannot be a fixed-reg.
(check-true
 (has-msg? (diag-messages (list (list 'a 'temp #f b32))
                          (list (list 'a 'x0))
                          '() (list (list '(li a 1) #f)))
           #rx"writable GPR"))

;; A fixed temp may be read as physical input without becoming a live-in.
(define-values (readfixed-fun readfixed-ds)
  (lower (diag-fun (list (list 'v 'out 'x b32)
                         (list 'sf 'temp #f b32))
                   (list (list 'sf 'x27))
                   '()
                   (list (list '(addi v sf 0) #f)))
         diag-plan))
(check-equal? (map diagnostic-msg readfixed-ds) '())
(define readfixed-mod (make-core-module 'm '() (list readfixed-fun)))
(check-equal? (verify-core readfixed-mod) '())
(define readfixed-cfg (build-cfg readfixed-fun))
(define readfixed-live (liveness readfixed-fun readfixed-cfg))
(check-equal? (verify-live-info readfixed-fun readfixed-cfg readfixed-live) '())
(define readfixed-asm (findf core-asm? (core-fun-instrs readfixed-fun)))
(check-equal? (core-asm-reads readfixed-asm) '())
(define readfixed-problem
  (interference readfixed-fun readfixed-cfg readfixed-live
                (compute-weights readfixed-fun readfixed-cfg readfixed-live)))
(define-values (readfixed-alloc readfixed-alloc-ds) (allocate readfixed-problem))
(check-equal? readfixed-alloc-ds '())
(define readfixed-spill
  (spill-slots readfixed-fun readfixed-cfg readfixed-alloc readfixed-live '()))
(define readfixed-final
  (materialize-fallback-fun readfixed-fun readfixed-cfg readfixed-live
                            readfixed-alloc readfixed-spill))
(check-equal? (verify-final readfixed-final) '())
(define readfixed-final-asm (findf core-asm? (core-fun-instrs readfixed-final)))
(define readfixed-raw (car (core-asm-raw-instrs readfixed-final-asm)))
(check-equal? (car readfixed-raw) 'addi)
(check-equal? (caddr readfixed-raw) 'x27)

(printf "tests/core/asm: ok\n")
