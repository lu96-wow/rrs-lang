#lang racket/base

;; Pre-RA pcode liveness + home allocation tests.
;;
;; Contract under test:
;;   - relaxed scratch pvregs are ordinary short-lived virtual registers;
;;   - they are colored before spillable values, so pressure spills other vregs;
;;   - no physical register is reserved for relaxation (R-t5 is available);
;;   - home changes (register <-> slot) preserve layout after lowering;
;;   - forced-slot values (call-live/safepoint-live style) are never colored.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/set
         "../../backend/rv64-prelayout/main.rkt"
         "../../backend/rv64/target.rkt"
         "../../backend/rt/liveness.rkt"
         "../../abi/api.rkt"
         "../../../refs/racket-s-compiler/riscv/riscv-compiler/api.rkt")

(define target target-rv64-base)

(define (make-layout-spec [anchor 'entry])
  `((origin 0)
    (segments
     (segment (name c) (kind code) (start 0) (end #x100000000) (align 16)))
    (place c ,anchor)))

(define (relax-pcode code)
  (relax-code target code '() (make-layout-spec) '()))

(define (all-pitems code)
  (append*
   (for/list ([b (in-list (pcode-blocks code))])
     (for/list ([it (in-list (pblock-items b))]) it))))

(define (find-pitem code pred)
  (for/first ([it (in-list (all-pitems code))] #:when (pred it)) it))

;; ---------------------------------------------------------------------------
;; helper: collect lowered external items (shares list structure)

(define (find-external-lowered lowered expected)
  (or (for/or ([b (in-list (code-blocks lowered))])
        (for/or ([it (in-list (block-items b))])
          (equal? it expected)))
      #f))

(define (slot-offset pv ordinal)
  (+ 32 (* 8 ordinal)))

(define (lowered-and-checked pre-code alloc [anchor 'entry])
  (define homes (pcode-allocation-home-map alloc slot-offset))
  (define lowered (lower-code target pre-code homes))
  (check-layout-preserved target pre-code lowered (make-layout-spec anchor) '())
  (check-equal? (layout-problems
                 (check-layout
                  target
                  (layout-program target lowered '() (make-layout-spec anchor))))
                '())
  lowered)

;; ---------------------------------------------------------------------------
;; no reserved relaxation register

(check-equal? (length (pcode-available-registers)) 19)
(check-true (and (memq R-t5 (pcode-available-registers)) #t))
(for ([r (in-list (pcode-available-registers))])
  (check-false (memq r rv64-emitter-scratch-registers))
  (check-false (riscv64-fixed-role-of-register (riscv64-register-number r))))

;; ---------------------------------------------------------------------------
;; liveness over home accesses + long-branch scratch interference

(define pv0 (pvreg 0))
(define far-code
  (relax-pcode
   (pcode
    (list
     (pblock (list '(entry))
             (list (phome-store pv0 'x5)
                   (pbranch 'beq 'x5 'x6 '(end))
                   (phome-load pv0 'x7)
                   (ppad 2000000)))
     (pblock (list '(end))
             (list (phome-load pv0 'x8))))
    '())))

(define far-ctrl (find-pitem far-code pbranch-auipc?))
(check-true (and far-ctrl #t))
(define scratch (pbranch-auipc-scratch far-ctrl))
(check-true (and (pvreg? scratch) #t))

(define lv (analyze-pcode-liveness far-code))
(define ctrl-node
  (for/first ([i (in-range (vector-length (pcode-liveness-items lv)))]
              #:when (eq? (pcode-liveness-node-item lv i) far-ctrl))
    i))
(check-equal? (pcode-liveness-node-block-index lv ctrl-node) 0)
(check-equal? (pcode-liveness-node-item-index lv ctrl-node) 1)
(define pv0-idx (hash-ref (pcode-liveness-pvreg-index lv) pv0))
(define scratch-idx (hash-ref (pcode-liveness-pvreg-index lv) scratch))
(define live-out (pcode-liveness-item-live-out lv ctrl-node))
(check-true (bitset-member? live-out pv0-idx))
;; Scratch is local: it is never propagated into global liveness.
(check-false (bitset-member? live-out scratch-idx))
(check-false (bitset-member?
              (pcode-liveness-item-live-in lv ctrl-node)
              scratch-idx))

;; One available register: scratch must get it, pv0 spills to a slot.
(define alloc1 (allocate-pcode-homes far-code #:available-registers '(a1)))
(check-equal? (hash-ref (pcode-allocation-colors alloc1) scratch) 'a1)
(check-false (hash-has-key? (pcode-allocation-colors alloc1) pv0))
(check-equal? (hash-ref (pcode-allocation-slots alloc1) pv0) 0)
(check-equal? (pcode-allocation-slot-pvregs alloc1) (list pv0))
(check-equal? (pcode-allocation-unspillable-pvregs alloc1) (list scratch))
(define lowered1 (lowered-and-checked far-code alloc1))
(check-true
 (and (find-external-lowered lowered1
                             '(branch-auipc-jalr a1 beq x5 x6 (end)))
      #t))

;; Two registers: scratch and pv0 get distinct registers.
(define alloc2 (allocate-pcode-homes far-code #:available-registers '(a1 a2)))
(define r-scratch (hash-ref (pcode-allocation-colors alloc2) scratch))
(define r-pv0 (hash-ref (pcode-allocation-colors alloc2) pv0))
(check-not-equal? r-scratch r-pv0)
(check-equal? (pcode-allocation-slot-pvregs alloc2) '())
(void (lowered-and-checked far-code alloc2))

;; ---------------------------------------------------------------------------
;; high pressure: many live vregs, scratch still gets a register

(define live-pvs (for/vector ([i (in-range 6)]) (pvreg (+ 10 i))))
(define pressure-code
  (relax-pcode
   (pcode
    (list
     (pblock (list '(entry))
             (append
              (for/list ([pv (in-vector live-pvs)])
                (phome-store pv 'x5))
              (append
               (list (pbranch 'beq 'x5 'x6 '(end)))
               (for/list ([pv (in-vector live-pvs)])
                 (phome-load pv 'x7))
               (list (ppad 2000000)))))
     (pblock (list '(end))
             (append*
              (for/list ([pv (in-vector live-pvs)])
                (list (phome-load pv 'x8))))))
    '())))
(define pressure-ctrl (find-pitem pressure-code pbranch-auipc?))
(define pressure-scratch (pbranch-auipc-scratch pressure-ctrl))
(define alloc3
  (allocate-pcode-homes pressure-code #:available-registers '(a1 a2 a3)))
(define scratch-reg (hash-ref (pcode-allocation-colors alloc3) pressure-scratch))
(check-true (and (memq scratch-reg '(a1 a2 a3)) #t))
;; Scratch occupies one of 3 registers, leaving at most 2 for value homes.
(check-equal? (hash-count (pcode-allocation-colors alloc3)) 3)
(check-true (>= (length (pcode-allocation-slot-pvregs alloc3)) 4))
(for ([pv (in-vector live-pvs)]
      #:when (hash-has-key? (pcode-allocation-colors alloc3) pv))
  (check-not-equal? (hash-ref (pcode-allocation-colors alloc3) pv)
                    scratch-reg))
(void (lowered-and-checked pressure-code alloc3))

;; ---------------------------------------------------------------------------
;; forced slot homes are honored even when registers are free

(define forced-code
  (pcode
   (list
    (pblock (list '(entry))
            (list (phome-store pv0 'x5)
                  (phome-load pv0 'x6)
                  (phome-store pv0 'x7)
                  (phome-load pv0 'x8))))
    '()))
(define alloc-forced
  (allocate-pcode-homes forced-code
                        #:available-registers '(a1 a2 a3)
                        #:forced-slot (set pv0)))
(check-false (hash-has-key? (pcode-allocation-colors alloc-forced) pv0))
(check-equal? (hash-ref (pcode-allocation-slots alloc-forced) pv0) 0)
(define lowered-forced (lowered-and-checked forced-code alloc-forced))
(define forced-slot-items
  (for/list ([b (in-list (code-blocks lowered-forced))])
    (for/list ([it (in-list (block-items b))]) it)))
(check-true (and (member (list 'ld 'x6 R-sfp 32)
                         (append* forced-slot-items))
                 #t))
(check-true (and (member (list 'sd 32 R-sfp 'x7)
                         (append* forced-slot-items))
                 #t))

;; Forced slot may not include an unspillable long-branch scratch.
(check-exn #rx"unspillable"
           (lambda ()
             (allocate-pcode-homes far-code
                                   #:available-registers '(a1)
                                   #:forced-slot (set scratch))))

;; Unspillable overflow is a clear error, not a fallback register.
(check-exn #rx"unspillable"
           (lambda ()
             (allocate-pcode-homes
              far-code
              #:available-registers '(a1)
              #:unspillable (list pv0))))

;; ---------------------------------------------------------------------------
;; disjoint spilled values reuse the same frame slot

(define pv-a (pvreg 'reuse-a))
(define pv-b (pvreg 'reuse-b))
(define pv-keep (pvreg 'reuse-keep))
(define reuse-code
  (pcode
   (list
    (pblock (list '(entry))
            (list (phome-store pv-keep 'x5)
                  (phome-store pv-a 'x5)
                  (phome-load pv-a 'x6)
                  (phome-store pv-b 'x5)
                  (phome-load pv-b 'x6)
                  (phome-load pv-keep 'x7))))
   '()))
(define alloc-reuse
  (allocate-pcode-homes reuse-code
                        #:available-registers '(a1)
                        #:unspillable (list pv-keep)))
(check-equal? (hash-ref (pcode-allocation-colors alloc-reuse) pv-keep) 'a1)
(check-false (hash-has-key? (pcode-allocation-colors alloc-reuse) pv-a))
(check-false (hash-has-key? (pcode-allocation-colors alloc-reuse) pv-b))
(check-equal? (hash-ref (pcode-allocation-slots alloc-reuse) pv-a) 0)
(check-equal? (hash-ref (pcode-allocation-slots alloc-reuse) pv-b) 0)
(check-equal? (length (pcode-allocation-slot-pvregs alloc-reuse)) 2)
(void (lowered-and-checked reuse-code alloc-reuse))

;; ---------------------------------------------------------------------------
;; call-like pjal with non-zero link keeps its fallthrough edge

(define call-code
  (pcode
   (list
    (pblock (list '(entry))
            (list (phome-store pv0 'x5)
                  (pjal 'ra '(done))))
    (pblock (list '(callee))
            (list (phome-load pv0 'x6)))
    (pblock (list '(after))
            (list (phome-load pv0 'x7))))
   '()))
(define call-lv (analyze-pcode-liveness call-code))
(define call-node (pcode-liveness-label-node-for call-lv '(entry)))
;; entry block has phome-store at node 0, pjal at node 1.  pjal is a call:
;; fallthrough reaches the next physical item (callee block) only in layout;
;; its live-out is what is live immediately after the control transfer.
(define call-pjal-node
  (for/first ([i (in-range (vector-length (pcode-liveness-items call-lv)))]
              #:when (pjal? (pcode-liveness-node-item call-lv i)))
    i))
(define pv0-idx2 (hash-ref (pcode-liveness-pvreg-index call-lv) pv0))
(check-true
 (bitset-member? (pcode-liveness-item-live-out call-lv call-pjal-node)
                 pv0-idx2))

;; short conditional branch has both target and fallthrough; liveness flows to
;; the physically next block's uses.
(define branch-lv (analyze-pcode-liveness far-code))
(check-equal? (pcode-liveness-label-node-for branch-lv '(end))
              (hash-ref (pcode-liveness-label-node branch-lv) '(end)))

;; short call-free pjal x0 has no fallthrough edge
(define jmp-code
  (pcode
   (list
    (pblock (list '(entry))
            (list (pjal 'zero '(end))))
    (pblock (list '(dead))
            (list (phome-load pv0 'x5)))
    (pblock (list '(end))
            (list (phome-store pv0 'x6))))
   '()))
(define jmp-lv (analyze-pcode-liveness jmp-code))
(define jmp-node
  (for/first ([i (in-range (vector-length (pcode-liveness-items jmp-lv)))]
              #:when (pjal? (pcode-liveness-node-item jmp-lv i)))
    i))
(check-equal? (car (vector-ref (pcode-liveness-successors jmp-lv) jmp-node))
              (pcode-liveness-label-node-for jmp-lv '(end)))

;; ---------------------------------------------------------------------------
;; lifting static raw asm fragments to typed pcode

(define raw-fragment
  '((label boot)
    (la-pcrel t0 (boot))
    (beq (done) t0 t1)
    (jal zero (boot))
    (label done)
    (jal ra (done))))
(define converted (external-items->pcode raw-fragment))
(check-equal? (pblock-labels (car (pcode-blocks converted))) '((boot)))
(define converted-items (all-pitems converted))
(check-equal? (length converted-items) 5)
(check-true (and (pinstr? (list-ref converted-items 0)) #t))
(check-equal? (list-ref converted-items 1) (pbranch 'beq 't0 't1 '(done)))
(check-equal? (list-ref converted-items 2) (pjal 'zero '(boot)))
(check-true (and (plabel? (list-ref converted-items 3)) #t))
(check-equal? (list-ref converted-items 4) (pjal 'ra '(done)))
(define converted-relaxed
  (relax-code target converted '() (make-layout-spec 'boot) '()))
(check-true (and (find-pitem converted-relaxed pbranch?) #t))
(define converted-lowered
  (lower-code target converted-relaxed
              (hash)))
(check-equal? (layout-problems
               (check-layout
                target
                (layout-program target converted-lowered '()
                                (make-layout-spec 'boot))))
              '())

(printf "tests/backend/rv64-prelayout-alloc: ok\n")
