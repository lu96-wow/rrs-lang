#lang racket/base

;; Scheme Core IR -> RV64 asm items + ABI metadata.
;;
;; Codegen baseline deliberately keeps values in frame slots and uses the
;; emitter scratch registers (t0..t4) for instruction templates.  This keeps
;; the first vertical slice small and correct; a later pass can introduce a
;; scheme LIR/register allocator without changing the Core IR or ABI.
;;
;; Frame convention (design/scheme-abi.md):
;;   SFP[0] return address, SFP[1] parent frame segment offset,
;;   slot 0 = hidden closure-self, slots 1..nparams = user parameters,
;;   remaining slots = result/temporaries.  All slots are class `value`.

(provide emit-scheme-program)

(require racket/list
         racket/vector
         "../../abi/api.rkt"
         "../../common/api.rkt"
         "../rv64/target.rkt"
         "../rv64/frame.rkt"
         "../rv64/layout.rkt"
         "../rv64/metadata.rkt"
         "../rv64/jump.rkt"
         "../rv64/asm.rkt"
         "ir.rkt")

(define abi-nparam-self 1)
(define trap-type 'sc_trap_type)
(define trap-arity 'sc_trap_arity)
(define trap-overflow 'sc_trap_overflow)
(define trap-alloc 'sc_trap_alloc)
(define overflow-helper 'sc_stack_overflow)
(define underflow-helper 'sc_stack_underflow)

(define (sc-entry-label id)
  (string->symbol (format "sc_entry_~a" id)))

(define (global-chain id) (list 'sc_global id))
(define (segment-cursor-chain) (list 'sc_runtime 'segment_cursor))

;; ---------------------------------------------------------------------------
;; frame / temp demand analysis

;; Maximum number of *extra* temporary slots needed to evaluate e when its
;; result destination slot is already provided by its parent.
(define (expr-peak e)
  (cond
    [(or (sc-const? e) (sc-local? e) (sc-free? e) (sc-global-ref? e)
         (sc-closure? e))
     0]
    [(sc-global-set!? e) (expr-peak (sc-global-set!-value e))]
    [(sc-set-local!? e) (expr-peak (sc-set-local!-value e))]
    [(sc-if? e)
     (max (add1 (expr-peak (sc-if-test e)))
          (expr-peak (sc-if-then e))
          (expr-peak (sc-if-alt e)))]
    [(sc-begin? e) (begin-peak (sc-begin-exprs e))]
    [(sc-prim? e)
     (children-peak (vector->list (sc-prim-args e)) 0)]
    [(sc-app? e)
     (children-peak
      (cons (sc-app-callee e) (vector->list (sc-app-args e)))
      0)]
    [(sc-direct-app? e)
     (children-peak
      (cons (sc-direct-app-self e) (vector->list (sc-direct-app-args e)))
      0)]
    [else (error 'emit-scheme-program "unsupported scheme Core IR: ~s" e)]))

(define (begin-peak xs)
  (define n (vector-length xs))
  (if (zero? n)
      0
      (for/fold ([mx (expr-peak (vector-ref xs (sub1 n)))])
                ([i (in-range (sub1 n))])
        (max mx (add1 (expr-peak (vector-ref xs i)))))))

(define (children-peak children start-count)
  (define n (+ start-count (length children)))
  (for/fold ([mx n])
            ([c (in-list children)]
             [i (in-naturals start-count)])
    (max mx (+ i 1 (expr-peak c)))))

(define (function-slot-count f)
  (define base (+ abi-nparam-self (sc-core-function-nparams f)))
  (define result-slot base)
  (define temp-base (add1 result-slot))
  (+ temp-base (expr-peak (sc-core-function-body f))))

;; ---------------------------------------------------------------------------
;; function emitter

(define (emit-function f fn-info)
  (define id (sc-core-function-id f))
  (define nparams (sc-core-function-nparams f))
  (define slot-count (function-slot-count f))
  (define result-slot (+ abi-nparam-self nparams))
  (define temp-base (add1 result-slot))
  (define frame-size (frame-size-for-slots slot-count))
  (define entry-label (sc-entry-label id))

  (define out-rev '())
  (define (emit! item) (set! out-rev (cons item out-rev)))
  (define deferred-rev '())
  (define (defer-stub! thunk)
    (set! deferred-rev (cons thunk deferred-rev)))
  (define label-counter 0)
  (define (fresh-label tag)
    (define l (string->symbol (format "sc_~a_~a_~a" id tag label-counter)))
    (set! label-counter (add1 label-counter))
    l)

  (define temp-top temp-base)
  (define (alloc-temp!)
    (when (>= temp-top slot-count)
      (error 'emit-scheme-program
             "internal temp exhaustion in ~a (slot-count ~a)" id slot-count))
    (define s temp-top)
    (set! temp-top (add1 s))
    s)
  (define (release-to! mark)
    (when (< mark temp-base)
      (error 'emit-scheme-program "internal bad temp mark"))
    (set! temp-top mark))

  (define (slot-off idx) (frame-slot-offset idx))
  (define (load-slot! reg slot)
    (emit! (list 'ld reg R-sfp (slot-off slot))))
  (define (store-slot! slot reg)
    (emit! (list 'sd (slot-off slot) R-sfp reg)))

  ;; Load a local/free ref value into `reg`.  Clobbers R-t3 for free refs.
  (define (load-ref! e reg)
    (cond
      [(sc-local? e) (load-slot! reg (sc-local-slot e))]
      [(sc-free? e)
       (load-slot! R-t3 0)
       (emit! (list 'ld reg R-t3 (+ abi-closure-free-offset
                                    (* 8 (sc-free-index e)))))]
      [else (error 'emit-scheme-program "expected local/free capture ref: ~s" e)]))

  (define (emit-store-dst! dst reg)
    (when dst (store-slot! dst reg)))

  (define (emit-const! value dst)
    (emit! (list 'li R-t0 value))
    (emit-store-dst! dst R-t0))

  (define (emit-tag-bool! dst) ; t2 = 0/1
    (emit! (list 'slli R-t2 R-t2 abi-tag-bits))
    (emit! (list 'ori R-t2 R-t2 abi-immediate-false))
    (emit-store-dst! dst R-t2))

  (define (emit-check-fixnum! reg)
    (emit! (list 'andi R-t2 reg abi-tag-mask))
    (emit! (list 'li R-t3 abi-tag-fixnum))
    (emit! (branch-form 'bne R-t2 R-t3 trap-type)))

  (define (emit-check-pair! reg)
    (emit! (list 'andi R-t1 reg abi-tag-mask))
    (emit! (branch-form 'bne R-t1 R-zero trap-type))
    (emit! (list 'ld R-t1 reg 0))
    (emit! (list 'srli R-t1 R-t1 abi-object-header-type-shift))
    (emit! (list 'li R-t2 #xffffff))
    (emit! (list 'and R-t1 R-t1 R-t2))
    (emit! (list 'li R-t2 (abi-type-code 'pair)))
    (emit! (branch-form 'bne R-t1 R-t2 trap-type)))

  ;; The object payload starts immediately after the 8-byte header at offset 0
  ;; of the header word itself, so header store offset is 0.
  (define (emit-alloc! size header)
    (emit! (list 'addi R-t0 R-ap 0))
    (emit! (list 'li R-t2 size))
    (emit! (list 'add R-t2 R-t0 R-t2))
    (emit! (branch-form 'bltu R-lim R-t2 trap-alloc))
    (emit! (list 'li R-t1 header))
    (emit! (list 'sd 0 R-t0 R-t1)))

  (define (emit-prim! op argslots dst)
    (define argc (length argslots))
    (define (slot->reg s reg) (load-slot! reg s))
    (cond
      [(memq op '(+ - *))
       (unless (= argc 2)
         (error 'emit-scheme-program "primitive ~a expects 2 args" op))
       (slot->reg (car argslots) R-t0)
       (slot->reg (cadr argslots) R-t1)
       (emit-check-fixnum! R-t0)
       (emit-check-fixnum! R-t1)
       (emit! (list 'srai R-t0 R-t0 abi-fixnum-shift))
       (emit! (list 'srai R-t1 R-t1 abi-fixnum-shift))
       (emit! (list (case op [(+) 'add] [(-) 'sub] [(*) 'mul])
                    R-t0 R-t0 R-t1))
       ;; signed 61-bit fixnum overflow check
       (emit! (list 'slli R-t2 R-t0 abi-fixnum-shift))
       (emit! (list 'srai R-t2 R-t2 abi-fixnum-shift))
       (emit! (branch-form 'bne R-t2 R-t0 trap-overflow))
       (emit! (list 'slli R-t0 R-t0 abi-fixnum-shift))
       (emit! (list 'ori R-t0 R-t0 abi-tag-fixnum))
       (emit-store-dst! dst R-t0)]
      [(memq op '(= < <= > >=))
       (unless (= argc 2)
         (error 'emit-scheme-program "primitive ~a expects 2 args" op))
       (slot->reg (car argslots) R-t0)
       (slot->reg (cadr argslots) R-t1)
       (emit-check-fixnum! R-t0)
       (emit-check-fixnum! R-t1)
       (emit! (list 'srai R-t0 R-t0 abi-fixnum-shift))
       (emit! (list 'srai R-t1 R-t1 abi-fixnum-shift))
       (case op
         [(=) (emit! (list 'sub R-t2 R-t0 R-t1))
              (emit! (list 'sltiu R-t2 R-t2 1))]
         [(<) (emit! (list 'slt R-t2 R-t0 R-t1))]
         [(<=) (emit! (list 'slt R-t2 R-t1 R-t0))
               (emit! (list 'xori R-t2 R-t2 1))]
         [(>) (emit! (list 'slt R-t2 R-t1 R-t0))]
         [(>=) (emit! (list 'slt R-t2 R-t0 R-t1))
               (emit! (list 'xori R-t2 R-t2 1))])
       (emit-tag-bool! dst)]
      [(eq? op 'eq?)
       (unless (= argc 2)
         (error 'emit-scheme-program "eq? expects 2 args"))
       (slot->reg (car argslots) R-t0)
       (slot->reg (cadr argslots) R-t1)
       (emit! (list 'xor R-t2 R-t0 R-t1))
       (emit! (list 'sltiu R-t2 R-t2 1))
       (emit-tag-bool! dst)]
      [(memq op '(null? not))
       (unless (= argc 1)
         (error 'emit-scheme-program "~a expects 1 arg" op))
       (slot->reg (car argslots) R-t0)
       (emit! (list 'li R-t2 (if (eq? op 'null?)
                                 abi-immediate-null
                                 abi-immediate-false)))
       (emit! (list 'sub R-t2 R-t0 R-t2))
       (emit! (list 'sltiu R-t2 R-t2 1))
       (emit-tag-bool! dst)]
      [(eq? op 'pair?)
       (unless (= argc 1)
         (error 'emit-scheme-program "pair? expects 1 arg"))
       (define false-l (fresh-label 'pair-false))
       (slot->reg (car argslots) R-t0)
       (emit! (list 'li R-t2 abi-immediate-false))
       (emit! (list 'andi R-t3 R-t0 abi-tag-mask))
       (emit! (branch-form 'bne R-t3 R-zero false-l))
       (emit! (list 'ld R-t1 R-t0 0))
       (emit! (list 'srli R-t1 R-t1 abi-object-header-type-shift))
       (emit! (list 'li R-t3 #xffffff))
       (emit! (list 'and R-t1 R-t1 R-t3))
       (emit! (list 'li R-t3 (abi-type-code 'pair)))
       (emit! (branch-form 'bne R-t1 R-t3 false-l))
       (emit! (list 'li R-t2 abi-immediate-true))
       (emit! (list 'label false-l))
       (emit-store-dst! dst R-t2)]
      [(eq? op 'cons)
       (unless (= argc 2)
         (error 'emit-scheme-program "cons expects 2 args"))
       (define header (abi-make-object-header abi-pair-size
                                              (abi-type-code 'pair)))
       (emit-alloc! abi-pair-size header)
       (slot->reg (car argslots) R-t1)
       (emit! (list 'sd abi-pair-car-offset R-t0 R-t1))
       (slot->reg (cadr argslots) R-t1)
       (emit! (list 'sd abi-pair-cdr-offset R-t0 R-t1))
       (emit! (list 'addi R-ap R-t2 0))
       (emit-store-dst! dst R-t0)]
      [(memq op '(car cdr))
       (unless (= argc 1)
         (error 'emit-scheme-program "~a expects 1 arg" op))
       (slot->reg (car argslots) R-t0)
       (emit-check-pair! R-t0)
       (emit! (list 'ld R-t0 R-t0
                    (if (eq? op 'car)
                        abi-pair-car-offset
                        abi-pair-cdr-offset)))
       (emit-store-dst! dst R-t0)]
      [else
       (error 'emit-scheme-program "unsupported scheme primitive ~a" op)]))

  (define (emit-make-closure! fn-id free-vals dst)
    (define nfree (vector-length free-vals))
    (define size (+ abi-closure-header-size (* 8 nfree)))
    (define header (abi-make-object-header size (abi-type-code 'closure)))
    (emit-alloc! size header) ; R-t0=obj, R-t2=new-ap
    (emit! (list 'la-pcrel R-t1
                 (code-desc-label-name fn-id)))
    (emit! (list 'sd abi-closure-code-desc-offset R-t0 R-t1))
    (for ([fv (in-vector free-vals)] [i (in-naturals)])
      (load-ref! fv R-t1)
      (emit! (list 'sd (+ abi-closure-free-offset (* 8 i)) R-t0 R-t1)))
    (emit! (list 'addi R-ap R-t2 0))
    (emit-store-dst! dst R-t0))

  (define (emit-init-segment-header! newseg link-reg ur-ret-reg ur-parent-reg)
    (emit! (list 'sd abi-segment-link-offset newseg link-reg))
    (emit! (list 'sd abi-segment-owner-offset newseg R-zero))
    (emit! (list 'li R-t4 rv64-segment-size))
    (emit! (list 'sd abi-segment-limit-offset newseg R-t4))
    (emit! (list 'sd abi-segment-used-offset newseg R-zero))
    (emit! (list 'sd abi-segment-flags-offset newseg R-zero))
    (emit! (list 'sd abi-segment-ur-ret-addr-offset newseg ur-ret-reg))
    (emit! (list 'sd abi-segment-ur-parent-sfp-offset newseg ur-parent-reg))
    (emit! (list 'sd abi-segment-reserved-offset newseg R-zero)))

  (define (emit-situate-segment! newseg)
    (emit! (list 'addi R-seg newseg 0))
    (emit! (list 'li R-t4 rv64-segment-size))
    (emit! (list 'add R-slim newseg R-t4)))

  (define (emit-store-frame-args! frame-reg closure-slot argslots)
    ;; closure-slot -> frame slot0 (+16), args -> +24...
    (load-slot! R-t0 closure-slot)
    (emit! (list 'sd (+ abi-frame-header-bytes (* 8 0)) frame-reg R-t0))
    (for ([as (in-list argslots)] [i (in-naturals)])
      (load-slot! R-t0 as)
      (emit! (list 'sd (+ abi-frame-header-bytes (* 8 (add1 i)))
                   frame-reg R-t0))))

  (define (emit-dynamic-call! callee-slot argslots dst)
    (define argc (length argslots))
    (define ret-l (fresh-label 'ret))
    (define ovf-l (fresh-label 'ovf))
    (define cont-l (fresh-label 'ovfc))
    ;; t0 = closure, t1 = code-desc
    (load-slot! R-t0 callee-slot)
    (emit! (list 'ld R-t1 R-t0 abi-closure-code-desc-offset))
    (emit! (list 'ld R-t2 R-t1 abi-code-desc-nparam-offset))
    (emit! (list 'li R-t3 (+ abi-nparam-self argc)))
    (emit! (branch-form 'bne R-t2 R-t3 trap-arity))
    (emit! (list 'ld R-t3 R-t1 abi-code-desc-frame-size-offset))
    (emit! (list 'li R-t4 frame-size))
    (emit! (list 'add R-t4 R-sfp R-t4))       ; new frame base
    (emit! (list 'add R-t2 R-t4 R-t3))        ; frame end
    (emit! (branch-form 'bltu R-slim R-t2 ovf-l))
    (emit! (list 'la-pcrel R-t0 (list ret-l)))
    (emit! (list 'sd abi-frame-return-offset R-t4 R-t0))
    (emit! (list 'sub R-t0 R-sfp R-seg))
    (emit! (list 'sd abi-frame-parent-offset R-t4 R-t0))
    (emit-store-frame-args! R-t4 callee-slot argslots)
    (emit! (list 'addi R-sfp R-t4 0))
    (emit! (list 'ld R-t1 R-t1 abi-code-desc-entry-offset))
    (emit! (list 'jalr R-zero R-t1 0))
    (emit! (list 'label ret-l))
    (emit-store-dst! dst R-rv)
    (defer-stub!
     (lambda ()
       (emit! (list 'label ovf-l))
       (emit! (list 'la-pcrel R-t4 (list cont-l)))
       (emit! (jump-form overflow-helper))
       (emit! (list 'label cont-l))
       ;; R-t1 = new segment base; R-sfp/R-seg still old caller.
       (emit! (list 'addi R-t2 R-t1 0))        ; newseg base
       (emit! (list 'la-pcrel R-t3 (list ret-l)))
       (emit! (list 'sub R-t0 R-sfp R-seg))
       (emit-init-segment-header! R-t2 R-seg R-t3 R-t0)
       (emit-situate-segment! R-t2)
       (emit! (list 'li R-t3 abi-segment-first-frame-offset))
       (emit! (list 'add R-t3 R-t2 R-t3))      ; new frame base
       (emit! (list 'la-pcrel R-t0 (list ret-l)))
       (emit! (list 'sd abi-frame-return-offset R-t3 R-t0))
       (emit! (list 'sd abi-frame-parent-offset R-t3 R-zero))
       (emit-store-frame-args! R-t3 callee-slot argslots)
       ;; reload entry from closure in old caller frame
       (load-slot! R-t1 callee-slot)
       (emit! (list 'ld R-t1 R-t1 abi-closure-code-desc-offset))
       (emit! (list 'ld R-t1 R-t1 abi-code-desc-entry-offset))
       (emit! (list 'addi R-sfp R-t3 0))
       (emit! (list 'jalr R-zero R-t1 0)))))

  (define (emit-direct-call! callee-id self-slot argslots dst)
    (define callee-info (hash-ref fn-info callee-id))
    (define callee-frame-size (car callee-info))
    (define argc (length argslots))
    (define ret-l (fresh-label 'dret))
    (define ovf-l (fresh-label 'dovf))
    (define cont-l (fresh-label 'dovfc))
    (emit! (list 'li R-t3 callee-frame-size))
    (emit! (list 'li R-t4 frame-size))
    (emit! (list 'add R-t4 R-sfp R-t4))
    (emit! (list 'add R-t2 R-t4 R-t3))
    (emit! (branch-form 'bltu R-slim R-t2 ovf-l))
    (emit! (list 'la-pcrel R-t0 (list ret-l)))
    (emit! (list 'sd abi-frame-return-offset R-t4 R-t0))
    (emit! (list 'sub R-t0 R-sfp R-seg))
    (emit! (list 'sd abi-frame-parent-offset R-t4 R-t0))
    (emit-store-frame-args! R-t4 self-slot argslots)
    (emit! (list 'addi R-sfp R-t4 0))
    (emit! (jump-form (sc-entry-label callee-id)))
    (emit! (list 'label ret-l))
    (emit-store-dst! dst R-rv)
    (defer-stub!
     (lambda ()
       (emit! (list 'label ovf-l))
       (emit! (list 'la-pcrel R-t4 (list cont-l)))
       (emit! (jump-form overflow-helper))
       (emit! (list 'label cont-l))
       (emit! (list 'addi R-t2 R-t1 0))
       (emit! (list 'la-pcrel R-t3 (list ret-l)))
       (emit! (list 'sub R-t0 R-sfp R-seg))
       (emit-init-segment-header! R-t2 R-seg R-t3 R-t0)
       (emit-situate-segment! R-t2)
       (emit! (list 'li R-t3 abi-segment-first-frame-offset))
       (emit! (list 'add R-t3 R-t2 R-t3))
       (emit! (list 'la-pcrel R-t0 (list ret-l)))
       (emit! (list 'sd abi-frame-return-offset R-t3 R-t0))
       (emit! (list 'sd abi-frame-parent-offset R-t3 R-zero))
       (emit-store-frame-args! R-t3 self-slot argslots)
       (emit! (list 'addi R-sfp R-t3 0))
       (emit! (jump-form (sc-entry-label callee-id))))))

  ;; emit-expr: result into dst slot or discard (#f).
  (define (emit-expr e dst)
    (cond
      [(not dst)
       (define mark temp-top)
       (define t (alloc-temp!))
       (emit-expr e t)
       (release-to! mark)]
      [(sc-const? e) (emit-const! (sc-const-value e) dst)]
      [(sc-local? e)
       (load-slot! R-t0 (sc-local-slot e))
       (store-slot! dst R-t0)]
      [(sc-free? e)
       (load-ref! e R-t0)
       (store-slot! dst R-t0)]
      [(sc-global-ref? e)
       (emit! (list 'la-pcrel R-t0 (global-chain (sc-global-ref-id e))))
       (emit! (list 'ld R-t0 R-t0 0))
       (store-slot! dst R-t0)]
      [(sc-global-set!? e)
       (emit-expr (sc-global-set!-value e) dst)
       (load-slot! R-t0 dst)
       (emit! (list 'la-pcrel R-t1 (global-chain (sc-global-set!-id e))))
       (emit! (list 'sd 0 R-t1 R-t0))
       (emit-const! abi-immediate-unspecified dst)]
      [(sc-set-local!? e)
       (emit-expr (sc-set-local!-value e) dst)
       (load-slot! R-t0 dst)
       (store-slot! (sc-set-local!-slot e) R-t0)
       (emit-const! abi-immediate-unspecified dst)]
      [(sc-if? e)
       (define mark temp-top)
       (define t (alloc-temp!))
       (emit-expr (sc-if-test e) t)
       (define then-l (fresh-label 'then))
       (define else-l (fresh-label 'else))
       (define join-l (fresh-label 'join))
       (load-slot! R-t0 t)
       (emit! (list 'li R-t1 abi-immediate-false))
       (release-to! mark)
       (emit! (branch-form 'bne R-t0 R-t1 then-l))
       (emit! (jump-form else-l))
       (emit! (list 'label then-l))
       (emit-expr (sc-if-then e) dst)
       (emit! (jump-form join-l))
       (emit! (list 'label else-l))
       (emit-expr (sc-if-alt e) dst)
       (emit! (list 'label join-l))]
      [(sc-begin? e)
       (define xs (sc-begin-exprs e))
       (define n (vector-length xs))
       (cond
         [(zero? n) (emit-const! abi-immediate-unspecified dst)]
         [else
          (for ([i (in-range (sub1 n))])
            (define mark temp-top)
            (define t (alloc-temp!))
            (emit-expr (vector-ref xs i) t)
            (release-to! mark))
          (emit-expr (vector-ref xs (sub1 n)) dst)])]
      [(sc-prim? e)
       (define mark temp-top)
       (define argslots
         (for/list ([a (in-vector (sc-prim-args e))])
           (define t (alloc-temp!))
           (emit-expr a t)
           t))
       (emit-prim! (sc-prim-op e) argslots dst)
       (release-to! mark)]
      [(sc-app? e)
       (define mark temp-top)
       (define cslot (alloc-temp!))
       (emit-expr (sc-app-callee e) cslot)
       (define argslots
         (for/list ([a (in-vector (sc-app-args e))])
           (define t (alloc-temp!))
           (emit-expr a t)
           t))
       (emit-dynamic-call! cslot argslots dst)
       (release-to! mark)]
      [(sc-closure? e)
       (emit-make-closure! (sc-closure-fn-id e) (sc-closure-free-vals e) dst)]
      [(sc-direct-app? e)
       (define mark temp-top)
       (define self-slot (alloc-temp!))
       (emit-expr (sc-direct-app-self e) self-slot)
       (define argslots
         (for/list ([a (in-vector (sc-direct-app-args e))])
           (define t (alloc-temp!))
           (emit-expr a t)
           t))
       (emit-direct-call! (sc-direct-app-fn-id e) self-slot argslots dst)
       (release-to! mark)]
      [else
       (error 'emit-scheme-program "unsupported scheme Core IR: ~s" e)]))

  (emit! (list 'label entry-label))
  (emit-expr (sc-core-function-body f) result-slot)
  ;; function epilogue: return result in R-rv
  (load-slot! R-rv result-slot)
  (emit! (list 'ld R-t0 R-sfp abi-frame-return-offset))
  (emit! (list 'ld R-t1 R-sfp abi-frame-parent-offset))
  (emit! (branch-form 'beq R-t1 R-zero underflow-helper))
  (emit! (list 'add R-sfp R-seg R-t1))
  (emit! (list 'jalr R-zero R-t0 0))
  ;; deferred overflow stubs
  (for ([thunk (in-list (reverse deferred-rev))])
    (thunk))
  (unless (= temp-top temp-base)
    (error 'emit-scheme-program
           "internal temp imbalance in ~a: top ~a base ~a"
           id temp-top temp-base))

  (define slot-classes (make-vector slot-count 'value))
  (define fd (frame-desc-from-slot-classes frame-size
                                           (+ abi-nparam-self nparams)
                                           slot-classes))
  (define cd (make-code-desc id entry-label fd 0 '()))
  (values (reverse out-rev) cd))

;; ---------------------------------------------------------------------------
;; program / image assembly

(define (emit-scheme-program program)
  (unless (sc-core-program? program)
    (error 'emit-scheme-program "expected sc-core-program, got ~s" program))
  (define functions (sc-core-program-functions program))
  (define fn-info
    (for/hash ([f (in-vector functions)])
      (define slot-count (function-slot-count f))
      (values (sc-core-function-id f)
              (list (frame-size-for-slots slot-count)
                    slot-count
                    (sc-core-function-nparams f)))))
  (define emitted
    (for/list ([f (in-vector functions)])
      (call-with-values (lambda () (emit-function f fn-info)) list)))
  (define body-items (append* (for/list ([e (in-list emitted)]) (car e))))
  (define code-descs (map cadr emitted))
  (define rodata-items
    (append
     (append* (for/list ([cd (in-list code-descs)]) (code-desc->rich-data cd)))
     (builtin-type-desc->rich-data)))
  (define rodata-labels
    (append
     (append* (for/list ([cd (in-list code-descs)]) (code-desc->labels cd)))
     (builtin-type-desc-labels)))

  ;; Globals start as the `undefined` immediate (nonzero -> data segment).
  (define data-rich-data
    (append*
     (for/list ([g (in-vector (sc-core-program-globals program))])
       (list (list 'align 8)
             (cons 'label (global-chain (sc-core-global-id g)))
             (list 'b64 abi-immediate-undefined)))))
  (define data-labels
    (for/list ([g (in-vector (sc-core-program-globals program))])
      (global-chain (sc-core-global-id g))))
  (define cursor-chain (segment-cursor-chain))
  (define bss-items
    (list (list 'align 8)
          (cons 'label cursor-chain)
          (list 'reserve 8)))
  (define bss-labels (list cursor-chain))

  (define start-fn (sc-core-program-start-fn program))
  (define boot-label 'sc_boot)
  (define finish-label 'sc_finish)
  (define halt-label 'sc_halt)

  (define boot-items
    `((label ,boot-label)
      (li ,R-t0 ,rv64-boot-stack-address)
      (sd ,abi-segment-link-offset ,R-t0 ,R-zero)
      (sd ,abi-segment-owner-offset ,R-t0 ,R-zero)
      (li ,R-t1 ,rv64-boot-stack-limit)
      (sd ,abi-segment-limit-offset ,R-t0 ,R-t1)
      (sd ,abi-segment-used-offset ,R-t0 ,R-zero)
      (li ,R-t1 ,abi-segment-flag-bottom)
      (sd ,abi-segment-flags-offset ,R-t0 ,R-t1)
      (sd ,abi-segment-ur-ret-addr-offset ,R-t0 ,R-zero)
      (sd ,abi-segment-ur-parent-sfp-offset ,R-t0 ,R-zero)
      (sd ,abi-segment-reserved-offset ,R-t0 ,R-zero)
      (la-pcrel ,R-t2 ,(list finish-label))
      (sd ,rv64-boot-first-frame-offset ,R-t0 ,R-t2)
      (sd ,rv64-boot-first-frame-parent-offset ,R-t0 ,R-zero)
      (sd ,rv64-boot-initial-sfp-offset ,R-t0 ,R-t2)
      (li ,R-t1 ,rv64-boot-first-frame-offset)
      (sd ,rv64-boot-initial-parent-sfp-offset ,R-t0 ,R-t1)
      (addi ,R-seg ,R-t0 0)
      (li ,R-t1 ,rv64-boot-stack-limit)
      (add ,R-slim ,R-seg ,R-t1)
      (addi ,R-sfp ,R-t0 ,rv64-boot-initial-sfp-offset)
      (li ,R-ctx 0)
      (li ,R-t0 ,rv64-scheme-heap-start)
      (addi ,R-ap ,R-t0 0)
      (li ,R-t1 ,rv64-scheme-heap-end)
      (addi ,R-lim ,R-t1 0)
      (li ,R-t0 ,rv64-segment-arena-start)
      (la-pcrel ,R-t1 (sc_runtime segment_cursor))
      (sd 0 ,R-t1 ,R-t0)
      ,(jump-form (sc-entry-label start-fn))))

  ;; finish adapter: main result is a tagged fixnum for the test exit-code
  ;; convention; untag it before the shared trap/halt exit.
  (define finish-items
    `((label ,finish-label)
      (srai ,R-rv ,R-rv ,abi-fixnum-shift)
      ,(jump-form halt-label)))

  (define halt-items
    `((label ,halt-label)
      (li ,R-t0 ,rv64-boot-trap-address)
      (li ,R-t1 16)
      (sll ,R-t2 ,R-rv ,R-t1)
      (li ,R-t3 ,rv64-boot-trap-magic)
      (or ,R-t2 ,R-t2 ,R-t3)
      (sw 0 ,R-t0 ,R-t2)
      ,(jump-form halt-label)))

  (define trap-items
    `((label ,trap-type)
      (li ,R-rv 12)
      ,(jump-form halt-label)
      (label ,trap-arity)
      (li ,R-rv 13)
      ,(jump-form halt-label)
      (label ,trap-overflow)
      (li ,R-rv 14)
      ,(jump-form halt-label)
      (label ,trap-alloc)
      (li ,R-rv 15)
      ,(jump-form halt-label)))

  (define overflow-ok-l 'sc_stack_overflow_ok)
  (define overflow-items
    `((label ,overflow-helper)
      (la-pcrel ,R-t0 (sc_runtime segment_cursor))
      (ld ,R-t0 ,R-t0 0)
      (li ,R-t2 ,rv64-segment-size)
      (add ,R-t3 ,R-t0 ,R-t2)
      (li ,R-t1 ,rv64-segment-arena-end)
      ,(branch-form 'bgeu R-t1 R-t3 overflow-ok-l)
      (li ,R-rv 6)
      ,(jump-form halt-label)
      (label ,overflow-ok-l)
      (la-pcrel ,R-t1 (sc_runtime segment_cursor))
      (sd 0 ,R-t1 ,R-t3)
      (addi ,R-t1 ,R-t0 0)
      (jalr ,R-zero ,R-t4 0)))

  (define underflow-items
    `((label ,underflow-helper)
      (ld ,R-t0 ,R-seg ,abi-segment-link-offset)
      (ld ,R-t2 ,R-seg ,abi-segment-ur-ret-addr-offset)
      (ld ,R-t3 ,R-seg ,abi-segment-ur-parent-sfp-offset)
      (addi ,R-seg ,R-t0 0)
      (ld ,R-t4 ,R-seg ,abi-segment-limit-offset)
      (add ,R-slim ,R-seg ,R-t4)
      (add ,R-sfp ,R-t0 ,R-t3)
      (jalr ,R-zero ,R-t2 0)))

  (define program-items
    (append boot-items body-items finish-items halt-items trap-items
            overflow-items underflow-items))
  (define defined-labels
    (for/list ([item (in-list program-items)]
               #:when (and (pair? item) (eq? (car item) 'label)))
      (cadr item)))
  (asm-program program-items rodata-items defined-labels rodata-labels
               data-rich-data data-labels bss-items bss-labels))
