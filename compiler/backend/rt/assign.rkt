#lang racket/base

;; Assignment: replace every vreg by its allocated home (preg or frame slot)
;; and finalize frame layout.  The output remains the same LIR instruction and
;; block structs, now in located (non-vreg) form.

(provide (struct-out located-function)
         (struct-out located-program)
         assign-function
         assign-program)

(require racket/list
         racket/vector
         "ir.rkt"
         "liveness.rkt"
         "regalloc.rkt"
         "../rv64/layout.rkt")

(struct located-function
  (function            ; lir-function with operands rewritten to preg/slot/imm
   home                ; vector vreg-id -> preg or slot operand
   nparams
   slot-count           ; includes reserved ABI parameter slots 0..nparams-1
   frame-size
   slot-classes         ; vector of 'raw
   call-live-map        ; hash (cons block-idx item-idx) -> sorted physical slots
   liveness
   allocation)
  #:transparent)

(struct located-program
  (entry functions globals) ; functions: vector of located-function
  #:transparent)

(define (sorted-unique xs) (sort (remove-duplicates xs) <))

(define (rewrite-operand o home nvregs)
  (cond
    [(vreg? o)
     (define id (vreg-id o))
     (unless (< id nvregs)
       (error 'assign "vreg ~a out of range 0..~a" id (sub1 nvregs)))
     (vector-ref home id)]
    [(or (imm? o) (preg? o) (slot? o) (global? o) (label? o)) o]
    [else (error 'assign "invalid operand: ~s" o)]))

(define (rewrite-args args home nvregs)
  (for/vector ([a (in-vector args)])
    (rewrite-operand a home nvregs)))

(define (rewrite-instr inst home nvregs)
  (cond
    [(lir-param? inst)
     (lir-param (rewrite-operand (lir-param-dst inst) home nvregs)
                (lir-param-index inst))]
    [(lir-const? inst)
     (lir-const (rewrite-operand (lir-const-dst inst) home nvregs)
                (lir-const-value inst))]
    [(lir-mov? inst)
     (lir-mov (rewrite-operand (lir-mov-dst inst) home nvregs)
              (rewrite-operand (lir-mov-src inst) home nvregs))]
    [(lir-unop? inst)
     (lir-unop (lir-unop-op inst)
               (lir-unop-type inst)
               (rewrite-operand (lir-unop-dst inst) home nvregs)
               (rewrite-operand (lir-unop-src inst) home nvregs))]
    [(lir-binop? inst)
     (lir-binop (lir-binop-op inst)
                (lir-binop-type inst)
                (rewrite-operand (lir-binop-dst inst) home nvregs)
                (rewrite-operand (lir-binop-a inst) home nvregs)
                (rewrite-operand (lir-binop-b inst) home nvregs))]
    [(lir-load? inst)
     (lir-load (lir-load-type inst)
               (rewrite-operand (lir-load-dst inst) home nvregs)
               (rewrite-operand (lir-load-addr inst) home nvregs)
               (lir-load-offset inst))]
    [(lir-store? inst)
     (lir-store (lir-store-type inst)
                (rewrite-operand (lir-store-value inst) home nvregs)
                (rewrite-operand (lir-store-addr inst) home nvregs)
                (lir-store-offset inst))]
    [(lir-addr-of? inst)
     (define t (lir-addr-of-target inst))
     (lir-addr-of (rewrite-operand (lir-addr-of-dst inst) home nvregs)
                  (if (operand? t) (rewrite-operand t home nvregs) t))]
    [(lir-global-load? inst)
     (lir-global-load (rewrite-operand (lir-global-load-dst inst) home nvregs)
                      (lir-global-load-name inst))]
    [(lir-global-store? inst)
     (lir-global-store (lir-global-store-name inst)
                       (rewrite-operand (lir-global-store-src inst) home nvregs))]
    [(lir-call? inst)
     (define dst (lir-call-dst inst))
     (lir-call (and dst (rewrite-operand dst home nvregs))
               (lir-call-callee inst)
               (rewrite-args (lir-call-args inst) home nvregs))]
    [(lir-asm? inst)
     ;; asm bindings are rewritten to located operands; asm raw operands stay
     ;; as asm-name references until emission materializes them.
     (define desc (lir-asm-desc inst))
     (define binds
       (for/vector ([b (in-vector (asm-desc-binds desc))])
         (define loc (rewrite-operand (asm-binding-vreg b) home nvregs))
         (cond
           [(asm-in? b) (asm-in loc (asm-in-name b))]
           [(asm-out? b) (asm-out loc (asm-out-name b))]
           [(asm-inout? b) (asm-inout loc (asm-inout-name b))]
           [(asm-temp? b) (asm-temp loc (asm-temp-name b) (asm-temp-type b))]
           [else (error 'assign "invalid asm binding ~s" b)])))
     (lir-asm (asm-desc binds
                        (asm-desc-fixed-regs desc)
                        (asm-desc-effects desc)
                        (asm-desc-raw-instrs desc)))]
    [else (error 'assign "not a LIR instruction: ~s" inst)]))

(define (rewrite-term term home nvregs)
  (cond
    [(lir-jump? term) term]
    [(lir-branch? term)
     (lir-branch (lir-branch-op term)
                 (rewrite-operand (lir-branch-a term) home nvregs)
                 (rewrite-operand (lir-branch-b term) home nvregs)
                 (lir-branch-true-label term)
                 (lir-branch-false-label term))]
    [(lir-ret? term)
     (define v (lir-ret-value term))
     (lir-ret (and v (rewrite-operand v home nvregs)))]
    [(lir-tailcall? term)
     (lir-tailcall (lir-tailcall-callee term)
                   (rewrite-args (lir-tailcall-args term) home nvregs))]
    [else (error 'assign "not a LIR terminator: ~s" term)]))

(define (compute-call-live-map fn liveness home nvregs)
  (define out (make-hash))
  (define blocks (lir-function-blocks fn))
  (for ([b (in-vector blocks)] [bi (in-naturals)])
    (define instrs (lir-block-instrs b))
    (for ([inst (in-vector instrs)] [ii (in-naturals)])
      (when (lir-call? inst)
        (define call-live (liveness-call-live-bitset liveness bi ii))
        (define slots
          (for/list ([v (in-list (bitset-members call-live))])
            (define h (vector-ref home v))
            (unless (slot? h)
              (error 'assign
                     "call-live vreg ~a in ~a was not forced to a slot (home ~s)"
                     v (lir-function-name fn) h))
            (slot-index h)))
        (hash-set! out (cons bi ii) (sort (remove-duplicates slots) <)))))
  out)

(define (assign-function fn liveness alloc)
  (unless (and (lir-function? fn)
               (liveness-result? liveness)
               (allocation? alloc))
    (error 'assign "assign-function expects lir-function, liveness, allocation"))
  (define nvregs (lir-function-nvregs fn))
  (define nparams (lir-function-nparams fn))
  (define colors (allocation-colors alloc))
  (unless (= (vector-length colors) nvregs)
    (error 'assign "allocation color vector length mismatch for ~a"
           (lir-function-name fn)))
  ;; Precolored asm vregs must retain their fixed physical register.
  (for ([(v p) (in-hash (allocation-fixed-map alloc))])
    (unless (eq? (vector-ref colors v) p)
      (error 'assign "fixed vreg ~a in ~a lost its color ~a (got ~s)"
             v (lir-function-name fn) p (vector-ref colors v))))
  ;; Reserve slots 0..nparams-1 for ABI parameter slots.  Every vreg with a
  ;; slot home (forced or spilled) gets its own slot after the parameter area.
  (define home (make-vector nvregs #f))
  (define next-slot nparams)
  (for ([v (in-range nvregs)])
    (define c (vector-ref colors v))
    (if c
        (vector-set! home v (preg c))
        (begin
          (vector-set! home v (slot next-slot))
          (set! next-slot (add1 next-slot)))))
  (define slot-count next-slot)
  (define slot-classes (make-vector slot-count 'raw))
  (define frame-size (frame-size-for-slots slot-count))

  (define located-fn
    (lir-function
     (lir-function-name fn)
     nparams
     (lir-function-ret fn)
     nvregs
     (for/vector ([b (in-vector (lir-function-blocks fn))])
       (lir-block
        (lir-block-label b)
        (for/vector ([inst (in-vector (lir-block-instrs b))])
          (rewrite-instr inst home nvregs))
        (rewrite-term (lir-block-term b) home nvregs)))))

  (define call-live-map
    (compute-call-live-map located-fn liveness home nvregs))

  (located-function located-fn home nparams slot-count frame-size
                    slot-classes call-live-map liveness alloc))

(define (assign-program program liveness-by-name alloc-by-name)
  (define located-fns
    (for/vector ([fn (in-vector (lir-program-functions program))])
      (define name (lir-function-name fn))
      (define lv (hash-ref liveness-by-name name
                           (lambda ()
                             (error 'assign "missing liveness for ~a" name))))
      (define al (hash-ref alloc-by-name name
                           (lambda ()
                             (error 'assign "missing allocation for ~a" name))))
      (assign-function fn lv al)))
  (located-program (lir-program-entry program)
                   located-fns
                   (lir-program-globals program)))
