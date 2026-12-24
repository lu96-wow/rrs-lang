#lang racket/base

;; Scheme located LIR -> RV64 asm items + ABI metadata (S2).
;;
;; Values live in allocated registers or frame-slot homes; templates use the
;; reserved emitter scratch registers t0..t4.  Frame convention and safepoint
;; save slots follow design/scheme-abi.md and design/scheme-compiler.md §2.5.
;; GC metadata (design/scheme-gc.md): every safepoint site emits a 48B
;; gc_info + live_mask; frame headers carry return_gc_info directly (24B scheme
;; frame header) and GC scans frames in O(1) without PC-keyed tables.

(provide emit-scheme-program
         current-scheme-semispace-bytes)

(require racket/list
         racket/vector
         "../../srt/compile.rkt"
         "../../abi/api.rkt"
         "../../../compiler/common/api.rkt"
         "../rv64/target.rkt"
         "../rv64/frame.rkt"
         "../rv64/layout.rkt"
         "../rv64/metadata.rkt"
         "../rv64/jump.rkt"
         "../rv64/asm.rkt"
         "lir.rkt"
         "assign.rkt")

;; Compile-time semispace size knob (bytes per space).  Tests parameterize
;; this to a tiny value to force many GC cycles; production uses the full
;; 8 MiB semispace from target.rkt.
(define current-scheme-semispace-bytes (make-parameter rv64-scheme-semispace-bytes))

(define abi-nparam-self 1)
(define trap-type 'sc_trap_type)
(define trap-arity 'sc_trap_arity)
(define trap-overflow 'sc_trap_overflow)
(define trap-alloc 'sc_trap_alloc)
(define trap-heap-corrupt 'sc_trap_heap_corrupt)
(define trap-invalid-tag 'sc_trap_invalid_tag)
(define overflow-helper 'sc_stack_overflow)
(define underflow-helper 'sc_stack_underflow)

(define (label-chain-for lbl)
  (if (pair? lbl) lbl (list lbl)))

(define (fn-start-label id) (string->symbol (format "sc_fn_start_~a" id)))
(define (fn-end-label id) (string->symbol (format "sc_fn_end_~a" id)))

(define (global-chain id) (list 'sc_global id))
(define (segment-cursor-chain) (list 'sc_runtime 'segment_cursor))
(define (segment-free-chain) (list 'sc_runtime 'segment_free))
(define (runtime-scratch-chain) (list 'sc_runtime 'scratch))

;; Raw scratch slots in the scheme bss area (never part of GC root ranges).
(define scratch-capture-total-offset 0)
(define scratch-resume-cont-offset 8)
(define scratch-resume-value-offset 16)
(define runtime-scratch-bytes 32)

;; ---------------------------------------------------------------------------
;; function emitter

(define (emit-function lf fn-info helpers)
  (define fn (located-function-function lf))
  (define id (sl-function-id fn))
  (define nparams (located-function-nparams lf))
  (define frame-size (located-function-frame-size lf))
  (define slot-classes (located-function-slot-classes lf))
  (define site-map (located-function-site-map lf))
  (define gc-helper (hash-ref helpers 'sc_gc_alloc_raw))
  (define helper-budget (srt-helper-budget gc-helper))
  (define helper-entry (srt-helper-link-label gc-helper))
  (define helper-params (srt-helper-param-offsets gc-helper))
  (define (helper-param-offset i)
    (vector-ref helper-params i))

  (define out-rev '())
  (define (emit! item) (set! out-rev (cons item out-rev)))
  (define deferred-rev '())
  (define (defer-stub! thunk) (set! deferred-rev (cons thunk deferred-rev)))
  (define label-counter 0)
  (define (fresh-label tag)
    (define l (string->symbol (format "sc_~a_~a_~a" id tag label-counter)))
    (set! label-counter (add1 label-counter))
    l)
  (define site-order-rev '())
  (define emitted-sites (make-hash))
  (define (emit-site-label! site)
    (define info (hash-ref site-map site
                           (lambda ()
                             (error 'emit-scheme-program
                                    "site ~a not in assign site-map for ~a" site id))))
    (when (hash-has-key? emitted-sites site)
      (error 'emit-scheme-program "site ~a emitted twice in ~a" site id))
    (hash-set! emitted-sites site #t)
    (set! site-order-rev (cons info site-order-rev))
    (emit! (list 'label (sl-site-info-label info))))

  (define (site-info site) (hash-ref site-map site))

  (define (site-gc-info-label site)
    (scheme-gc-info-label-name id site))

  (define (site-kind-code kind)
    (case kind
      [(call) abi-gc-info-site-kind-call-return]
      [(alloc) abi-gc-info-site-kind-alloc-slow-resume]
      [(capture) abi-gc-info-site-kind-continuation-capture]
      [else (error 'emit-scheme-program "unknown site kind ~s" kind)]))

  (define (slot-off idx) (scheme-frame-slot-offset idx))

  ;; Operand helpers -------------------------------------------------------
  (define (operand->reg! o reg)
    (cond
      [(sl-preg? o)
       (define r (sl-preg-name o))
       (unless (eq? r reg) (emit! (list 'addi reg r 0)))]
      [(sl-imm? o) (emit! (list 'li reg (sl-imm-value o)))]
      [(sl-slot? o) (emit! (list 'ld reg R-sfp (slot-off (sl-slot-index o))))]
      [else
       (error 'emit-scheme-program "operand not value-loadable: ~s in ~a" o id)]))

  (define (store-result! dst reg)
    (cond
      [(not dst) (void)]
      [(sl-preg? dst)
       (define r (sl-preg-name dst))
       (unless (eq? r reg) (emit! (list 'addi r reg 0)))]
      [(sl-slot? dst) (emit! (list 'sd (slot-off (sl-slot-index dst)) R-sfp reg))]
      [else
       (error 'emit-scheme-program "result operand not register/slot: ~s in ~a" dst id)]))

  (define (emit-const! value dst)
    (emit! (list 'li R-t0 value))
    (store-result! dst R-t0))

  (define (emit-tag-bool-dst! dst) ; t2 = 0/1
    (emit! (list 'slli R-t2 R-t2 abi-tag-bits))
    (emit! (list 'ori R-t2 R-t2 abi-immediate-false))
    (store-result! dst R-t2))

  (define (emit-check-fixnum! reg)
    (emit! (list 'andi R-t2 reg abi-tag-mask))
    (emit! (list 'li R-t3 abi-tag-fixnum))
    (emit! (branch-form 'bne R-t2 R-t3 trap-type)))

  (define (emit-check-object-type! reg type-name)
    (emit! (list 'andi R-t1 reg abi-tag-mask))
    (emit! (branch-form 'bne R-t1 R-zero trap-type))
    (emit! (list 'ld R-t1 reg 0))
    (emit! (list 'srli R-t1 R-t1 abi-object-header-type-shift))
    (emit! (list 'li R-t2 #xffffff))
    (emit! (list 'and R-t1 R-t1 R-t2))
    (emit! (list 'li R-t2 (abi-type-code type-name)))
    (emit! (branch-form 'bne R-t1 R-t2 trap-type)))

  (define (emit-check-pair! reg) (emit-check-object-type! reg 'pair))
  (define (emit-check-box! reg) (emit-check-object-type! reg 'box))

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

  (define (emit-save-regs! save-map)
    (for ([p (in-list save-map)])
      (emit! (list 'sd (slot-off (cdr p)) R-sfp (car p)))))

  (define (emit-restore-regs! save-map)
    (for ([p (in-list save-map)])
      (emit! (list 'ld (car p) R-sfp (slot-off (cdr p))))))

  ;; segment.used is the high-water byte offset of active scheme frames.  The
  ;; capture helper copies [64, used) for each active segment, and resume
  ;; restores the same value.  OFFSET-REG holds a candidate offset; clobbers R-t1.
  (define (emit-raise-seg-used! offset-reg)
    (define skip (fresh-label 'used))
    (emit! (list 'ld R-t1 R-seg abi-segment-used-offset))
    (emit! (branch-form 'bgeu R-t1 offset-reg skip))
    (emit! (list 'sd abi-segment-used-offset R-seg offset-reg))
    (emit! (list 'label skip)))

  ;; A new segment's first frame starts at offset 64; a segment created for a
  ;; call/overflow has high-water used = 64 + callee frame size.
  (define (emit-set-new-seg-used-imm! seg-reg frame-size)
    (emit! (list 'li R-t0 (+ abi-segment-first-frame-offset frame-size)))
    (emit! (list 'sd abi-segment-used-offset seg-reg R-t0)))

  (define (emit-set-new-seg-used-reg! seg-reg frame-size-reg)
    (emit! (list 'li R-t0 abi-segment-first-frame-offset))
    (emit! (list 'add R-t0 R-t0 frame-size-reg))
    (emit! (list 'sd abi-segment-used-offset seg-reg R-t0)))

  ;; Runtime helper call frame helpers.  EMIT-ARGS! receives the helper frame
  ;; base register (always R-t2) and writes all helper parameters; it must
  ;; preserve R-t1/R-t2/R-seg/R-sfp and may clobber R-t0/R-t3/R-t4.
  (define (write-helper-const! base off value)
    (emit! (list 'li R-t0 value))
    (emit! (list 'sd off base R-t0)))

  (define (write-helper-label! base off lbl)
    (emit! (list 'la-pcrel R-t0 (label-chain-for lbl)))
    (emit! (list 'sd off base R-t0)))

  (define (write-helper-reg! base off reg)
    (emit! (list 'sd off base reg)))

  (define (emit-helper-call! helper ret-l emit-args!)
    (define h-budget (srt-helper-budget helper))
    (define h-entry (srt-helper-link-label helper))
    (define ovf-l (fresh-label 'rhovf))
    (define hcont-l (fresh-label 'rhcont))
    ;; Stack check: sfp + frame-size + helper budget <= slim.
    (emit! (list 'li R-t2 frame-size))
    (emit! (list 'add R-t2 R-sfp R-t2))
    (emit! (list 'li R-t3 h-budget))
    (emit! (list 'add R-t3 R-t2 R-t3))
    (emit! (branch-form 'bltu R-slim R-t3 ovf-l))
    ;; Fast path: build helper frame at R-t2.  Runtime helper frames are not
    ;; scanned by the scheme GC, so return_gc_info is zero; capture explicitly
    ;; passes the caller safepoint gc_info to the GC helper instead.
    (emit! (list 'la-pcrel R-t0 (list ret-l)))
    (emit! (list 'sd abi-scheme-frame-return-offset R-t2 R-t0))
    (emit! (list 'sub R-t0 R-sfp R-seg))
    (emit! (list 'sd abi-scheme-frame-parent-offset R-t2 R-t0))
    (emit! (list 'sd abi-scheme-frame-return-gc-info-offset R-t2 R-zero))
    (emit-args! R-t2)
    (emit! (list 'addi R-sfp R-t2 0))
    (emit! (jump-form h-entry))
    (emit! (list 'label ret-l))
    (defer-stub!
     (lambda ()
       (emit! (list 'label ovf-l))
       (emit! (list 'la-pcrel R-t4 (list hcont-l)))
       (emit! (jump-form overflow-helper))
       (emit! (list 'label hcont-l))
       ;; R-t1 = new segment base; old seg/sfp still describe caller.
       (emit! (list 'la-pcrel R-t2 (list ret-l)))
       (emit! (list 'sub R-t3 R-sfp R-seg))
       (emit-init-segment-header! R-t1 R-seg R-t2 R-t3)
       (emit! (list 'addi R-t2 R-t1 abi-segment-first-frame-offset))
       (emit! (list 'la-pcrel R-t0 (list ret-l)))
       (emit! (list 'sd abi-scheme-frame-return-offset R-t2 R-t0))
       (emit! (list 'sd abi-scheme-frame-parent-offset R-t2 R-zero))
       (emit! (list 'sd abi-scheme-frame-return-gc-info-offset R-t2 R-zero))
       (emit-args! R-t2)
       (emit-situate-segment! R-t1)
       (emit! (list 'addi R-sfp R-t2 0))
       (emit! (jump-form h-entry)))))

  ;; Allocation with a per-site slow stub (design/scheme-gc.md §2.2/§4.1):
  ;; fast path bumps ap/lim and initializes fields; slow path saves live
  ;; register-home values, labels the safepoint PC, calls sc_gc_alloc_raw,
  ;; restores registers and jumps back to the shared init sequence.
  ;; `emit-fields!` receives the object base register (R-t0) and must not
  ;; clobber R-t0/R-t2 (temporary object base / new ap).
  (define (emit-allocation! site size header dst emit-fields!)
    (define info (site-info site))
    (define site-l (sl-site-info-label info))
    (define save-map (sl-site-info-save-map info))
    (define init-l (fresh-label 'ainit))
    (define slow-l (fresh-label 'aslow))
    (define hovf-l (fresh-label 'ahovf))
    (define hcont-l (fresh-label 'ahcont))
    ;; fast path
    (emit! (list 'addi R-t0 R-ap 0))
    (emit! (list 'li R-t2 size))
    (emit! (list 'add R-t2 R-t0 R-t2))
    (emit! (branch-form 'bltu R-lim R-t2 slow-l))
    (emit! (list 'label init-l))
    (emit! (list 'li R-t1 header))
    (emit! (list 'sd 0 R-t0 R-t1))
    (emit-fields! R-t0)
    (emit! (list 'addi R-ap R-t2 0))
    (store-result! dst R-t0)
    ;; slow stub
    (defer-stub!
     (lambda ()
       (emit! (list 'label slow-l))
       (emit-save-regs! save-map)
       ;; helper raw frame at sfp + current frame-size; reserve the whole
       ;; static runtime call-chain budget so GC never overflows the stack.
       (emit! (list 'li R-t2 frame-size))
       (emit! (list 'add R-t2 R-sfp R-t2))
       (emit! (list 'li R-t3 helper-budget))
       (emit! (list 'add R-t3 R-t2 R-t3))
       (emit! (branch-form 'bltu R-slim R-t3 hovf-l))
       ;; Ordinary scheme-style direct call to the srt-compiled runtime helper:
       ;; caller-built 24B scheme frame, no hidden self, raw args at slot0..
       ;; No world/register boundary save is needed; runtime frames are simply
       ;; not scanned by the scheme GC.
       (emit! (list 'la-pcrel R-t0 (list site-l)))
       (emit! (list 'sd abi-scheme-frame-return-offset R-t2 R-t0))
       (emit! (list 'sub R-t0 R-sfp R-seg))
       (emit! (list 'sd abi-scheme-frame-parent-offset R-t2 R-t0))
       (emit! (list 'la-pcrel R-t0 (site-gc-info-label site)))
       (emit! (list 'sd abi-scheme-frame-return-gc-info-offset R-t2 R-t0))
       (emit! (list 'li R-t0 size))
       (emit! (list 'sd (helper-param-offset 0) R-t2 R-t0))
       (emit! (list 'addi R-t0 R-sfp 0))
       (emit! (list 'sd (helper-param-offset 1) R-t2 R-t0))
       (emit! (list 'la-pcrel R-t0 (site-gc-info-label site)))
       (emit! (list 'sd (helper-param-offset 2) R-t2 R-t0))
       (emit! (list 'addi R-t0 R-seg 0))
       (emit! (list 'sd (helper-param-offset 3) R-t2 R-t0))
       (emit! (list 'addi R-t0 R-ctx 0))
       (emit! (list 'sd (helper-param-offset 4) R-t2 R-t0))
       (emit! (list 'addi R-sfp R-t2 0))
       (emit! (jump-form helper-entry R-t4))
       ;; helper frame in a newly overflowed segment
       (emit! (list 'label hovf-l))
       (emit! (list 'la-pcrel R-t4 (list hcont-l)))
       (emit! (jump-form overflow-helper))
       (emit! (list 'label hcont-l))
       ;; R-t1 = new segment base; R-seg/R-sfp still describe the old scheme
       ;; frame/segment.  Link the new segment back to its caller frame so rt
       ;; underflow returns directly to the scheme resume site.
       (emit! (list 'la-pcrel R-t2 (list site-l)))
       (emit! (list 'sub R-t3 R-sfp R-seg))
       (emit-init-segment-header! R-t1 R-seg R-t2 R-t3)
       (emit! (list 'addi R-t2 R-t1 abi-segment-first-frame-offset))
       (emit! (list 'la-pcrel R-t0 (list site-l)))
       (emit! (list 'sd abi-scheme-frame-return-offset R-t2 R-t0))
       (emit! (list 'sd abi-scheme-frame-parent-offset R-t2 R-zero))
       (emit! (list 'la-pcrel R-t0 (site-gc-info-label site)))
       (emit! (list 'sd abi-scheme-frame-return-gc-info-offset R-t2 R-t0))
       (emit! (list 'li R-t0 size))
       (emit! (list 'sd (helper-param-offset 0) R-t2 R-t0))
       (emit! (list 'addi R-t0 R-sfp 0))
       (emit! (list 'sd (helper-param-offset 1) R-t2 R-t0))
       (emit! (list 'la-pcrel R-t0 (site-gc-info-label site)))
       (emit! (list 'sd (helper-param-offset 2) R-t2 R-t0))
       (emit! (list 'addi R-t0 R-seg 0))
       (emit! (list 'sd (helper-param-offset 3) R-t2 R-t0))
       (emit! (list 'addi R-t0 R-ctx 0))
       (emit! (list 'sd (helper-param-offset 4) R-t2 R-t0))
       (emit-situate-segment! R-t1)
       (emit! (list 'addi R-sfp R-t2 0))
       (emit! (jump-form helper-entry R-t4))
       ;; helper returns here (branch-free normal / overflow returns)
       (emit-site-label! site)
       (emit-restore-regs! save-map)
       ;; Runtime GC returns the new raw object address in rv and has already
       ;; updated the scheme context from/to spaces.  The caller reloads the
       ;; scheme ap/lim fixed registers from obj/size and ctx.from-end.
       (emit! (list 'addi R-t0 R-rv 0))
       (emit! (list 'li R-t2 size))
       (emit! (list 'add R-ap R-t0 R-t2))
       (emit! (list 'addi R-t2 R-ap 0))
       (emit! (list 'ld R-lim R-ctx abi-ctx-from-end-offset))
       (emit! (jump-form init-l R-t4)))))

  ;; Primitive templates ---------------------------------------------------
  (define (emit-prim! op args dst)
    (define argc (vector-length args))
    (define (arg i) (vector-ref args i))
    (cond
      [(memq op '(+ - *))
       (unless (= argc 2)
         (error 'emit-scheme-program "primitive ~a expects 2 args" op))
       (operand->reg! (arg 0) R-t0)
       (operand->reg! (arg 1) R-t1)
       (emit-check-fixnum! R-t0)
       (emit-check-fixnum! R-t1)
       (emit! (list 'srai R-t0 R-t0 abi-fixnum-shift))
       (emit! (list 'srai R-t1 R-t1 abi-fixnum-shift))
       (if (eq? op '*)
           ;; Full 64x64->128 high half check prevents wrapping-overflow cases
           ;; such as 2^32 * 2^32 == 2^64 (low 64 bits would look like 0).
           (begin
             (emit! (list 'mul R-t2 R-t0 R-t1))
             (emit! (list 'mulh R-t3 R-t0 R-t1))
             (emit! (list 'srai R-t4 R-t2 63))
             (emit! (branch-form 'bne R-t3 R-t4 trap-overflow))
             (emit! (list 'slli R-t4 R-t2 abi-fixnum-shift))
             (emit! (list 'srai R-t4 R-t4 abi-fixnum-shift))
             (emit! (branch-form 'bne R-t4 R-t2 trap-overflow))
             (emit! (list 'slli R-t0 R-t2 abi-fixnum-shift))
             (emit! (list 'ori R-t0 R-t0 abi-tag-fixnum)))
           (begin
             (emit! (list (if (eq? op '+) 'add 'sub) R-t0 R-t0 R-t1))
             (emit! (list 'slli R-t2 R-t0 abi-fixnum-shift))
             (emit! (list 'srai R-t2 R-t2 abi-fixnum-shift))
             (emit! (branch-form 'bne R-t2 R-t0 trap-overflow))
             (emit! (list 'slli R-t0 R-t0 abi-fixnum-shift))
             (emit! (list 'ori R-t0 R-t0 abi-tag-fixnum))))
       (store-result! dst R-t0)]
      [(memq op '(= < <= > >=))
       (unless (= argc 2)
         (error 'emit-scheme-program "primitive ~a expects 2 args" op))
       (operand->reg! (arg 0) R-t0)
       (operand->reg! (arg 1) R-t1)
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
       (emit-tag-bool-dst! dst)]
      [(eq? op 'eq?)
       (unless (= argc 2)
         (error 'emit-scheme-program "eq? expects 2 args"))
       (operand->reg! (arg 0) R-t0)
       (operand->reg! (arg 1) R-t1)
       (emit! (list 'xor R-t2 R-t0 R-t1))
       (emit! (list 'sltiu R-t2 R-t2 1))
       (emit-tag-bool-dst! dst)]
      [(memq op '(null? not))
       (unless (= argc 1)
         (error 'emit-scheme-program "~a expects 1 arg" op))
       (operand->reg! (arg 0) R-t0)
       (emit! (list 'li R-t2 (if (eq? op 'null?)
                                 abi-immediate-null
                                 abi-immediate-false)))
       (emit! (list 'sub R-t2 R-t0 R-t2))
       (emit! (list 'sltiu R-t2 R-t2 1))
       (emit-tag-bool-dst! dst)]
      [(eq? op 'pair?)
       (unless (= argc 1)
         (error 'emit-scheme-program "pair? expects 1 arg"))
       (define false-l (fresh-label 'pair-false))
       (operand->reg! (arg 0) R-t0)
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
       (store-result! dst R-t2)]
      [(memq op '(car cdr))
       (unless (= argc 1)
         (error 'emit-scheme-program "~a expects 1 arg" op))
       (operand->reg! (arg 0) R-t0)
       (emit-check-pair! R-t0)
       (emit! (list 'ld R-t0 R-t0
                    (if (eq? op 'car)
                        abi-pair-car-offset
                        abi-pair-cdr-offset)))
       (store-result! dst R-t0)]
      [else
       (error 'emit-scheme-program "unsupported scheme primitive ~a" op)]))

  ;; Calls -----------------------------------------------------------------
  (define (emit-dynamic-call! inst)
    (define dst (sl-call-dst inst))
    (define callee (sl-call-callee inst))
    (define args (sl-call-args inst))
    (define site (sl-call-site inst))
    (define argc (vector-length args))
    (define info (site-info site))
    (define ret-l (sl-site-info-label info))
    (define save-map (sl-site-info-save-map info))
    (define ovf-l (fresh-label 'ovf))
    (define cont-l (fresh-label 'ovfc))
    (emit-save-regs! save-map)
    ;; t0=callee, t1=code-desc
    (operand->reg! callee R-t0)
    (emit! (list 'ld R-t1 R-t0 abi-closure-code-desc-offset))
    (emit! (list 'ld R-t2 R-t1 abi-code-desc-nparam-offset))
    (emit! (list 'li R-t3 (+ abi-nparam-self argc)))
    (emit! (branch-form 'bne R-t2 R-t3 trap-arity))
    (emit! (list 'ld R-t2 R-t1 abi-code-desc-frame-size-offset))
    (emit! (list 'li R-t3 frame-size))
    (emit! (list 'add R-t4 R-sfp R-t3))      ; new frame base
    (emit! (list 'add R-t3 R-t4 R-t2))       ; frame end
    (emit! (branch-form 'bltu R-slim R-t3 ovf-l))
    (emit! (list 'la-pcrel R-t0 (list ret-l)))
    (emit! (list 'sd abi-scheme-frame-return-offset R-t4 R-t0))
    (emit! (list 'sub R-t0 R-sfp R-seg))
    (emit! (list 'sd abi-scheme-frame-parent-offset R-t4 R-t0))
    (emit! (list 'la-pcrel R-t0 (site-gc-info-label site)))
    (emit! (list 'sd abi-scheme-frame-return-gc-info-offset R-t4 R-t0))
    ;; callee closure -> slot 0
    (operand->reg! callee R-t0)
    (emit! (list 'sd (+ abi-scheme-frame-header-bytes 0) R-t4 R-t0))
    ;; user args -> slots 1..argc
    (for ([i (in-range argc)])
      (operand->reg! (vector-ref args i) R-t0)
      (emit! (list 'sd (+ abi-scheme-frame-header-bytes (* 8 (add1 i)))
                   R-t4 R-t0)))
    ;; seg.used = max(seg.used, new_frame_base + target_frame_size - seg)
    (emit! (list 'ld R-t0 R-t1 abi-code-desc-entry-offset))
    (emit! (list 'sub R-t3 R-t4 R-seg))
    (emit! (list 'add R-t3 R-t3 R-t2))
    (emit-raise-seg-used! R-t3)
    (emit! (list 'addi R-sfp R-t4 0))
    (emit! (list 'jalr R-zero R-t0 0))
    (emit-site-label! site)
    (emit-restore-regs! save-map)
    (store-result! dst R-rv)
    (defer-stub!
     (lambda ()
       (emit! (list 'label ovf-l))
       (emit! (list 'la-pcrel R-t4 (list cont-l)))
       (emit! (jump-form overflow-helper))
       (emit! (list 'label cont-l))
       ;; R-t1 = new segment base; old seg/sfp still live.
       (emit! (list 'la-pcrel R-t2 (list ret-l)))
       (emit! (list 'sub R-t3 R-sfp R-seg))
       (emit-init-segment-header! R-t1 R-seg R-t2 R-t3)
       (emit! (list 'addi R-t2 R-t1 abi-segment-first-frame-offset))
       (emit! (list 'la-pcrel R-t0 (list ret-l)))
       (emit! (list 'sd abi-scheme-frame-return-offset R-t2 R-t0))
       (emit! (list 'sd abi-scheme-frame-parent-offset R-t2 R-zero))
       (emit! (list 'la-pcrel R-t0 (site-gc-info-label site)))
       (emit! (list 'sd abi-scheme-frame-return-gc-info-offset R-t2 R-t0))
       (operand->reg! callee R-t0)
       (emit! (list 'sd (+ abi-scheme-frame-header-bytes 0) R-t2 R-t0))
       (for ([i (in-range argc)])
         (operand->reg! (vector-ref args i) R-t0)
         (emit! (list 'sd (+ abi-scheme-frame-header-bytes (* 8 (add1 i)))
                      R-t2 R-t0)))
       (operand->reg! callee R-t0)
       (emit! (list 'ld R-t0 R-t0 abi-closure-code-desc-offset))
       (emit! (list 'ld R-t2 R-t0 abi-code-desc-frame-size-offset))
       (emit! (list 'ld R-t3 R-t0 abi-code-desc-entry-offset))
       (emit-set-new-seg-used-reg! R-t1 R-t2)
       (emit! (list 'addi R-t2 R-t1 abi-segment-first-frame-offset))
       (emit-situate-segment! R-t1)
       (emit! (list 'addi R-sfp R-t2 0))
       (emit! (list 'jalr R-zero R-t3 0)))))

  (define (emit-direct-call! inst)
    (define dst (sl-call-direct-dst inst))
    (define callee-id (sl-call-direct-fn-id inst))
    (define args (sl-call-direct-args inst))
    (define site (sl-call-direct-site inst))
    (define target (hash-ref fn-info callee-id
                             (lambda ()
                               (error 'emit-scheme-program
                                      "unknown direct callee ~a in ~a"
                                      callee-id id))))
    (define target-frame-size (car target))
    (define target-entry (cadr target))
    (define target-nparams (caddr target))
    (define argc (vector-length args))
    (unless (= argc target-nparams)
      (error 'emit-scheme-program
             "direct call ~a -> ~a arg count ~a != nparams ~a"
             id callee-id argc target-nparams))
    (define info (site-info site))
    (define ret-l (sl-site-info-label info))
    (define save-map (sl-site-info-save-map info))
    (define ovf-l (fresh-label 'dovf))
    (define cont-l (fresh-label 'dovfc))
    (emit-save-regs! save-map)
    (emit! (list 'li R-t3 target-frame-size))
    (emit! (list 'li R-t4 frame-size))
    (emit! (list 'add R-t4 R-sfp R-t4))
    (emit! (list 'add R-t2 R-t4 R-t3))
    (emit! (branch-form 'bltu R-slim R-t2 ovf-l))
    (emit! (list 'la-pcrel R-t0 (list ret-l)))
    (emit! (list 'sd abi-scheme-frame-return-offset R-t4 R-t0))
    (emit! (list 'sub R-t0 R-sfp R-seg))
    (emit! (list 'sd abi-scheme-frame-parent-offset R-t4 R-t0))
    (emit! (list 'la-pcrel R-t0 (site-gc-info-label site)))
    (emit! (list 'sd abi-scheme-frame-return-gc-info-offset R-t4 R-t0))
    (for ([i (in-range argc)])
      (operand->reg! (vector-ref args i) R-t0)
      (emit! (list 'sd (+ abi-scheme-frame-header-bytes (* 8 i)) R-t4 R-t0)))
    (emit! (list 'sub R-t0 R-t4 R-seg))
    (emit! (list 'addi R-t0 R-t0 target-frame-size))
    (emit-raise-seg-used! R-t0)
    (emit! (list 'addi R-sfp R-t4 0))
    (emit! (jump-form target-entry))
    (emit-site-label! site)
    (emit-restore-regs! save-map)
    (store-result! dst R-rv)
    (defer-stub!
     (lambda ()
       (emit! (list 'label ovf-l))
       (emit! (list 'la-pcrel R-t4 (list cont-l)))
       (emit! (jump-form overflow-helper))
       (emit! (list 'label cont-l))
       (emit! (list 'la-pcrel R-t2 (list ret-l)))
       (emit! (list 'sub R-t3 R-sfp R-seg))
       (emit-init-segment-header! R-t1 R-seg R-t2 R-t3)
       (emit! (list 'addi R-t2 R-t1 abi-segment-first-frame-offset))
       (emit! (list 'la-pcrel R-t0 (list ret-l)))
       (emit! (list 'sd abi-scheme-frame-return-offset R-t2 R-t0))
       (emit! (list 'sd abi-scheme-frame-parent-offset R-t2 R-zero))
       (emit! (list 'la-pcrel R-t0 (site-gc-info-label site)))
       (emit! (list 'sd abi-scheme-frame-return-gc-info-offset R-t2 R-t0))
       (for ([i (in-range argc)])
         (operand->reg! (vector-ref args i) R-t0)
         (emit! (list 'sd (+ abi-scheme-frame-header-bytes (* 8 i)) R-t2 R-t0)))
       (emit-set-new-seg-used-imm! R-t1 target-frame-size)
       (emit-situate-segment! R-t1)
       (emit! (list 'addi R-sfp R-t2 0))
       (emit! (jump-form target-entry)))))

  (define (emit-dynamic-tailcall! term)
    (define callee (sl-tailcall-callee term))
    (define args (sl-tailcall-args term))
    (define argc (vector-length args))
    (define srcs (vector-append (vector callee) args))
    (define nstaging (vector-length srcs))
    (define ovf-l (fresh-label 'tovf))
    (define cont-l (fresh-label 'tovfc))
    (define self-max-l (fresh-label 'tselfmax))
    (define inherit-l (fresh-label 'ttinherit))
    (define skip-free-l (fresh-label 'ttnofree))
    (define write-l (fresh-label 'ttwrite))
    (operand->reg! callee R-t0)
    (emit! (list 'ld R-t1 R-t0 abi-closure-code-desc-offset))
    (emit! (list 'ld R-t2 R-t1 abi-code-desc-nparam-offset))
    (emit! (list 'li R-t3 (+ abi-nparam-self argc)))
    (emit! (branch-form 'bne R-t2 R-t3 trap-arity))
    (emit! (list 'ld R-t2 R-t1 abi-code-desc-frame-size-offset))
    (emit! (list 'li R-t4 frame-size))
    (emit! (branch-form 'bgeu R-t4 R-t2 self-max-l))
    (emit! (list 'addi R-t4 R-t2 0))
    (emit! (list 'label self-max-l))
    (emit! (list 'add R-t4 R-sfp R-t4))
    (emit! (list 'li R-t3 (* 8 nstaging)))
    (emit! (list 'add R-t3 R-t4 R-t3))
    (emit! (branch-form 'bltu R-slim R-t3 ovf-l))
    (emit! (list 'ld R-t3 R-t1 abi-code-desc-entry-offset))
    (for ([i (in-range nstaging)])
      (operand->reg! (vector-ref srcs i) R-t0)
      (emit! (list 'sd (* 8 i) R-t4 R-t0)))
    (for ([i (in-range nstaging)])
      (emit! (list 'ld R-t0 R-t4 (* 8 i)))
      (emit! (list 'sd (+ abi-scheme-frame-header-bytes (* 8 i)) R-sfp R-t0)))
    ;; target frame now occupies sfp with size t2 (preserve entry in t0).
    (emit! (list 'addi R-t0 R-t3 0))
    (emit! (list 'sub R-t3 R-sfp R-seg))
    (emit! (list 'add R-t3 R-t3 R-t2))
    (emit-raise-seg-used! R-t3)
    (emit! (list 'jalr R-zero R-t0 0))
    (defer-stub!
     (lambda ()
       (emit! (list 'label ovf-l))
       (emit! (list 'la-pcrel R-t4 (list cont-l)))
       (emit! (jump-form overflow-helper))
       (emit! (list 'label cont-l))
       ;; R-t1 = new segment base.  Copy the old frame header's return
       ;; identity (return_pc + return_gc_info) into the new first frame.
       (emit! (list 'addi R-t3 R-t1 abi-segment-first-frame-offset))
       (emit! (list 'ld R-t0 R-sfp abi-scheme-frame-return-offset))
       (emit! (list 'sd abi-scheme-frame-return-offset R-t3 R-t0))
       (emit! (list 'sd abi-scheme-frame-parent-offset R-t3 R-zero))
       (emit! (list 'ld R-t2 R-sfp abi-scheme-frame-return-gc-info-offset))
       (emit! (list 'sd abi-scheme-frame-return-gc-info-offset R-t3 R-t2))
       ;; Segment underflow info points at the original caller frame.
       (emit! (list 'ld R-t0 R-sfp abi-scheme-frame-parent-offset))
       (emit! (branch-form 'beq R-t0 R-zero inherit-l))
       (emit! (list 'addi R-t3 R-t0 0))
       (emit! (list 'ld R-t2 R-sfp abi-scheme-frame-return-offset))
       (emit! (list 'addi R-t0 R-seg 0))
       (emit! (jump-form write-l R-t4))
       (emit! (list 'label inherit-l))
       ;; Old segment has no caller frames left: push it onto the arena free
       ;; list before loading its link/underflow record for the new segment.
       ;; The static boot segment is below the arena and is never recycled.
       (emit! (list 'li R-t0 rv64-segment-arena-start))
       (emit! (branch-form 'bltu R-seg R-t0 skip-free-l))
       (emit! (list 'la-pcrel R-t4 (segment-free-chain)))
       (emit! (list 'ld R-t0 R-t4 0))
       (emit! (list 'sd abi-segment-free-next-offset R-seg R-t0))
       (emit! (list 'sd 0 R-t4 R-seg))
       (emit! (list 'label skip-free-l))
       (emit! (list 'ld R-t0 R-seg abi-segment-link-offset))
       (emit! (list 'ld R-t2 R-seg abi-segment-ur-ret-addr-offset))
       (emit! (list 'ld R-t3 R-seg abi-segment-ur-parent-sfp-offset))
       (emit! (list 'label write-l))
       (emit-init-segment-header! R-t1 R-t0 R-t2 R-t3)
       (emit! (list 'addi R-t2 R-t1 abi-segment-first-frame-offset))
       (for ([i (in-range nstaging)])
         (operand->reg! (vector-ref srcs i) R-t0)
         (emit! (list 'sd (+ abi-scheme-frame-header-bytes (* 8 i)) R-t2 R-t0)))
       (operand->reg! callee R-t0)
       (emit! (list 'ld R-t0 R-t0 abi-closure-code-desc-offset))
       (emit! (list 'ld R-t4 R-t0 abi-code-desc-frame-size-offset))
       (emit-set-new-seg-used-reg! R-t1 R-t4)
       (emit! (list 'ld R-t3 R-t0 abi-code-desc-entry-offset))
       (emit-situate-segment! R-t1)
       (emit! (list 'addi R-sfp R-t2 0))
       (emit! (list 'jalr R-zero R-t3 0)))))

  (define (emit-direct-tailcall! term)
    (define callee-id (sl-tailcall-direct-fn-id term))
    (define args (sl-tailcall-direct-args term))
    (define target (hash-ref fn-info callee-id
                             (lambda ()
                               (error 'emit-scheme-program
                                      "unknown direct tail callee ~a in ~a"
                                      callee-id id))))
    (define target-frame-size (car target))
    (define target-entry (cadr target))
    (define target-nparams (caddr target))
    (define n (vector-length args))
    (unless (= n target-nparams)
      (error 'emit-scheme-program
             "direct tailcall ~a -> ~a arg count ~a != nparams ~a"
             id callee-id n target-nparams))
    (define max-size (max frame-size target-frame-size))
    (define ovf-l (fresh-label 'tdovf))
    (define cont-l (fresh-label 'tdovfc))
    (define inherit-l (fresh-label 'tdtinherit))
    (define skip-free-l (fresh-label 'tdtnofree))
    (define write-l (fresh-label 'tdtwrite))
    (emit! (list 'li R-t4 max-size))
    (emit! (list 'add R-t4 R-sfp R-t4))
    (emit! (list 'li R-t3 (* 8 n)))
    (emit! (list 'add R-t3 R-t4 R-t3))
    (emit! (branch-form 'bltu R-slim R-t3 ovf-l))
    (for ([i (in-range n)])
      (operand->reg! (vector-ref args i) R-t0)
      (emit! (list 'sd (* 8 i) R-t4 R-t0)))
    (for ([i (in-range n)])
      (emit! (list 'ld R-t0 R-t4 (* 8 i)))
      (emit! (list 'sd (+ abi-scheme-frame-header-bytes (* 8 i)) R-sfp R-t0)))
    (emit! (list 'sub R-t0 R-sfp R-seg))
    (emit! (list 'addi R-t0 R-t0 target-frame-size))
    (emit-raise-seg-used! R-t0)
    (emit! (jump-form target-entry))
    (defer-stub!
     (lambda ()
       (emit! (list 'label ovf-l))
       (emit! (list 'la-pcrel R-t4 (list cont-l)))
       (emit! (jump-form overflow-helper))
       (emit! (list 'label cont-l))
       (emit! (list 'addi R-t3 R-t1 abi-segment-first-frame-offset))
       (emit! (list 'ld R-t0 R-sfp abi-scheme-frame-return-offset))
       (emit! (list 'sd abi-scheme-frame-return-offset R-t3 R-t0))
       (emit! (list 'sd abi-scheme-frame-parent-offset R-t3 R-zero))
       (emit! (list 'ld R-t2 R-sfp abi-scheme-frame-return-gc-info-offset))
       (emit! (list 'sd abi-scheme-frame-return-gc-info-offset R-t3 R-t2))
       (emit! (list 'ld R-t0 R-sfp abi-scheme-frame-parent-offset))
       (emit! (branch-form 'beq R-t0 R-zero inherit-l))
       (emit! (list 'addi R-t3 R-t0 0))
       (emit! (list 'ld R-t2 R-sfp abi-scheme-frame-return-offset))
       (emit! (list 'addi R-t0 R-seg 0))
       (emit! (jump-form write-l R-t4))
       (emit! (list 'label inherit-l))
       ;; Old segment has no caller frames left: push it onto the arena free
       ;; list before loading its link/underflow record for the new segment.
       ;; The static boot segment is below the arena and is never recycled.
       (emit! (list 'li R-t0 rv64-segment-arena-start))
       (emit! (branch-form 'bltu R-seg R-t0 skip-free-l))
       (emit! (list 'la-pcrel R-t4 (segment-free-chain)))
       (emit! (list 'ld R-t0 R-t4 0))
       (emit! (list 'sd abi-segment-free-next-offset R-seg R-t0))
       (emit! (list 'sd 0 R-t4 R-seg))
       (emit! (list 'label skip-free-l))
       (emit! (list 'ld R-t0 R-seg abi-segment-link-offset))
       (emit! (list 'ld R-t2 R-seg abi-segment-ur-ret-addr-offset))
       (emit! (list 'ld R-t3 R-seg abi-segment-ur-parent-sfp-offset))
       (emit! (list 'label write-l))
       (emit-init-segment-header! R-t1 R-t0 R-t2 R-t3)
       (emit! (list 'addi R-t2 R-t1 abi-segment-first-frame-offset))
       (for ([i (in-range n)])
         (operand->reg! (vector-ref args i) R-t0)
         (emit! (list 'sd (+ abi-scheme-frame-header-bytes (* 8 i)) R-t2 R-t0)))
       (emit-set-new-seg-used-imm! R-t1 target-frame-size)
       (emit-situate-segment! R-t1)
       (emit! (list 'addi R-sfp R-t2 0))
       (emit! (jump-form target-entry R-t4)))))

  (define (emit-capture! inst)
    (define dst (sl-capture-dst inst))
    (define site (sl-capture-site inst))
    (define info (site-info site))
    (define site-l (sl-site-info-label info))
    (define save-map (sl-site-info-save-map info))
    (define normal-l (fresh-label 'capret))
    (define cap-helper (hash-ref helpers 'sc_stack_capture))
    (define cap-params (srt-helper-param-offsets cap-helper))
    (emit-save-regs! save-map)
    (emit-helper-call!
     cap-helper normal-l
     (lambda (base)
       ;; (caller_sfp, gc_info, caller_seg, ctx, resume_pc, scratch_addr)
       (write-helper-reg! base (vector-ref cap-params 0) R-sfp)
       (write-helper-label! base (vector-ref cap-params 1)
                            (site-gc-info-label site))
       (write-helper-reg! base (vector-ref cap-params 2) R-seg)
       (write-helper-reg! base (vector-ref cap-params 3) R-ctx)
       (write-helper-label! base (vector-ref cap-params 4) site-l)
       (write-helper-label! base (vector-ref cap-params 5)
                            (runtime-scratch-chain))))
    ;; Normal capture return: rv = new continuation; scratch+0 = total bytes
    ;; carved from the GC allocation.  GC swapped semispaces, so reinstall
    ;; ap/lim before resuming the site.
    (emit! (list 'addi R-t0 R-rv 0))
    (emit! (list 'la-pcrel R-t1 (runtime-scratch-chain)))
    (emit! (list 'ld R-t2 R-t1 scratch-capture-total-offset))
    (emit! (list 'add R-ap R-t0 R-t2))
    (emit! (list 'ld R-lim R-ctx abi-ctx-from-end-offset))
    ;; Site label is the continuation resume PC and the safepoint return label.
    (emit-site-label! site)
    (emit-restore-regs! save-map)
    (store-result! dst R-rv))

  (define (emit-resume! inst)
    (define cont (sl-resume-cont inst))
    (define value (sl-resume-value inst))
    (define restore-helper (hash-ref helpers 'sc_stack_restore))
    (define restore-params (srt-helper-param-offsets restore-helper))
    (define ret-l (fresh-label 'resret))
    ;; Keep cont/value in raw scratch globals across the helper call.
    (emit! (list 'la-pcrel R-t1 (runtime-scratch-chain)))
    (operand->reg! cont R-t0)
    (emit! (list 'sd scratch-resume-cont-offset R-t1 R-t0))
    (operand->reg! value R-t0)
    (emit! (list 'sd scratch-resume-value-offset R-t1 R-t0))
    (emit-helper-call!
     restore-helper ret-l
     (lambda (base)
       ;; (cont, cursor_addr, segment_size, arena_end)
       (emit! (list 'la-pcrel R-t3 (runtime-scratch-chain)))
       (emit! (list 'ld R-t0 R-t3 scratch-resume-cont-offset))
       (emit! (list 'sd (vector-ref restore-params 0) base R-t0))
       (write-helper-label! base (vector-ref restore-params 1)
                            (segment-cursor-chain))
       (write-helper-label! base (vector-ref restore-params 2)
                            (segment-free-chain))
       (write-helper-const! base (vector-ref restore-params 3) rv64-segment-size)
       (write-helper-const! base (vector-ref restore-params 4)
                            rv64-segment-arena-end)))
    ;; Helper returned the new top segment base in rv.  Recycle the old active
    ;; segment chain into the arena free list before switching stacks.  The
    ;; static boot segment lives below the arena and is retained.
    (define free-loop-l (fresh-label 'resfree))
    (define free-done-l (fresh-label 'resfreedone))
    (emit! (list 'la-pcrel R-t2 (segment-free-chain)))
    (emit! (list 'li R-t4 rv64-segment-arena-start))
    (emit! (list 'addi R-t0 R-seg 0))
    (emit! (list 'label free-loop-l))
    (emit! (branch-form 'beq R-t0 R-zero free-done-l))
    (emit! (branch-form 'bltu R-t0 R-t4 free-done-l))
    (emit! (list 'ld R-t1 R-t0 abi-segment-link-offset))
    (emit! (list 'ld R-t3 R-t2 0))
    (emit! (list 'sd abi-segment-free-next-offset R-t0 R-t3))
    (emit! (list 'sd 0 R-t2 R-t0))
    (emit! (list 'addi R-t0 R-t1 0))
    (emit! (jump-form free-loop-l))
    (emit! (list 'label free-done-l))
    ;; R-rv still holds the new top segment base.  Install the fresh stack and
    ;; jump to continuation.resume_pc with rv = delivered value.
    (emit! (list 'la-pcrel R-t1 (runtime-scratch-chain)))
    (emit! (list 'ld R-t2 R-t1 scratch-resume-cont-offset))
    (emit! (list 'ld R-t3 R-t1 scratch-resume-value-offset))
    (emit! (list 'ld R-t4 R-t2 abi-continuation-resume-pc-offset))
    (emit! (list 'ld R-t2 R-t2 abi-continuation-top-sfp-offset))
    (emit! (list 'add R-sfp R-rv R-t2))
    (emit! (list 'ld R-t1 R-rv abi-segment-limit-offset))
    (emit! (list 'add R-slim R-rv R-t1))
    (emit! (list 'addi R-seg R-rv 0))
    (emit! (list 'addi R-rv R-t3 0))
    (emit! (list 'jalr R-zero R-t4 0)))

  ;; Instructions ----------------------------------------------------------
  (define (emit-instr! inst)
    (cond
      [(sl-param? inst)
       (define index (sl-param-index inst))
       (unless (and (exact-nonnegative-integer? index) (< index nparams))
         (error 'emit-scheme-program
                "param index ~a out of range 0..~a in ~a"
                index (sub1 nparams) id))
       (emit! (list 'ld R-t0 R-sfp (scheme-frame-param-offset index)))
       (store-result! (sl-param-dst inst) R-t0)]
      [(sl-const? inst)
       (emit-const! (sl-const-value inst) (sl-const-dst inst))]
      [(sl-mov? inst)
       (operand->reg! (sl-mov-src inst) R-t0)
       (store-result! (sl-mov-dst inst) R-t0)]
      [(sl-local-load? inst)
       (define index (sl-local-load-index inst))
       (unless (and (exact-nonnegative-integer? index) (< index nparams))
         (error 'emit-scheme-program
                "local-load index ~a out of range 0..~a in ~a"
                index (sub1 nparams) id))
       (emit! (list 'ld R-t0 R-sfp (scheme-frame-param-offset index)))
       (store-result! (sl-local-load-dst inst) R-t0)]
      [(sl-local-store? inst)
       (define index (sl-local-store-index inst))
       (unless (and (exact-nonnegative-integer? index) (< index nparams))
         (error 'emit-scheme-program
                "local-store index ~a out of range 0..~a in ~a"
                index (sub1 nparams) id))
       (operand->reg! (sl-local-store-src inst) R-t0)
       (emit! (list 'sd (scheme-frame-param-offset index) R-sfp R-t0))]
      [(sl-free-load? inst)
       (operand->reg! (sl-free-load-self inst) R-t0)
       (emit! (list 'ld R-t0 R-t0
                    (+ abi-closure-free-offset (* 8 (sl-free-load-index inst)))))
       (store-result! (sl-free-load-dst inst) R-t0)]
      [(sl-free-store? inst)
       (operand->reg! (sl-free-store-self inst) R-t0)
       (operand->reg! (sl-free-store-src inst) R-t1)
       (emit! (list 'sd (+ abi-closure-free-offset
                           (* 8 (sl-free-store-index inst)))
                    R-t0 R-t1))]
      [(sl-box-alloc? inst)
       (define size abi-box-size)
       (emit-allocation!
        (sl-box-alloc-site inst)
        size
        (abi-make-object-header size (abi-type-code 'box))
        (sl-box-alloc-dst inst)
        (lambda (obj)
          (operand->reg! (sl-box-alloc-init inst) R-t1)
          (emit! (list 'sd abi-box-value-offset obj R-t1))))]
      [(sl-box-ref? inst)
       (operand->reg! (sl-box-ref-box inst) R-t0)
       (emit-check-box! R-t0)
       (emit! (list 'ld R-t0 R-t0 abi-box-value-offset))
       (store-result! (sl-box-ref-dst inst) R-t0)]
      [(sl-box-set!? inst)
       (operand->reg! (sl-box-set!-box inst) R-t0)
       (emit-check-box! R-t0)
       (operand->reg! (sl-box-set!-src inst) R-t1)
       (emit! (list 'sd abi-box-value-offset R-t0 R-t1))]
      [(sl-obj-alloc? inst)
       (define size (sl-obj-alloc-size inst))
       (unless (exact-nonnegative-integer? size)
         (error 'emit-scheme-program
                "obj-alloc size must be a compile-time integer in ~a: ~s"
                id size))
       (define type (sl-obj-alloc-type inst))
       (define code (if (symbol? type) (abi-type-code type) type))
       (emit-allocation! (sl-obj-alloc-site inst)
                         size
                         (abi-make-object-header size code)
                         (sl-obj-alloc-dst inst)
                         (lambda (obj) (void)))]
      [(sl-load? inst)
       (unless (eq? (sl-load-type inst) 'value)
         (error 'emit-scheme-program "unsupported sl-load type ~s in ~a"
                (sl-load-type inst) id))
       (operand->reg! (sl-load-addr inst) R-t0)
       (emit! (list 'ld R-t0 R-t0 (sl-load-offset inst)))
       (store-result! (sl-load-dst inst) R-t0)]
      [(sl-store? inst)
       (unless (eq? (sl-store-type inst) 'value)
         (error 'emit-scheme-program "unsupported sl-store type ~s in ~a"
                (sl-store-type inst) id))
       (operand->reg! (sl-store-value inst) R-t0)
       (operand->reg! (sl-store-addr inst) R-t1)
       (emit! (list 'sd (sl-store-offset inst) R-t1 R-t0))]
      [(sl-global-load? inst)
       (emit! (list 'la-pcrel R-t0 (global-chain (sl-global-load-gid inst))))
       (emit! (list 'ld R-t0 R-t0 0))
       (store-result! (sl-global-load-dst inst) R-t0)]
      [(sl-global-store? inst)
       (operand->reg! (sl-global-store-src inst) R-t0)
       (emit! (list 'la-pcrel R-t1 (global-chain (sl-global-store-gid inst))))
       (emit! (list 'sd 0 R-t1 R-t0))]
      [(sl-prim? inst)
       (emit-prim! (sl-prim-op inst) (sl-prim-args inst) (sl-prim-dst inst))]
      [(sl-closure-alloc? inst)
       (define fvs (sl-closure-alloc-free-vals inst))
       (define nfree (vector-length fvs))
       (define size (+ abi-closure-header-size (* 8 nfree)))
       (emit-allocation!
        (sl-closure-alloc-site inst)
        size
        (abi-make-object-header size (abi-type-code 'closure))
        (sl-closure-alloc-dst inst)
        (lambda (obj)
          (emit! (list 'la-pcrel R-t1 (code-desc-label-name
                                       (sl-closure-alloc-fn-id inst))))
          (emit! (list 'sd abi-closure-code-desc-offset obj R-t1))
          (for ([i (in-range nfree)])
            (operand->reg! (vector-ref fvs i) R-t1)
            (emit! (list 'sd (+ abi-closure-free-offset (* 8 i)) obj R-t1)))))]
      [(sl-call? inst) (emit-dynamic-call! inst)]
      [(sl-call-direct? inst) (emit-direct-call! inst)]
      [(sl-capture? inst) (emit-capture! inst)]
      [(sl-resume? inst) (emit-resume! inst)]
      [else
       (error 'emit-scheme-program "unsupported located instruction in ~a: ~s"
              id inst)]))

  ;; Terminators -----------------------------------------------------------
  (define (emit-terminator! term)
    (cond
      [(sl-jump? term)
       (emit! (jump-form (sl-jump-target term)))]
      [(sl-branch? term)
       (define true-l (sl-branch-true-label term))
       (define false-l (sl-branch-false-label term))
       (cond
         [(eq? true-l false-l) (emit! (jump-form true-l))]
         [else
          (operand->reg! (sl-branch-a term) R-t0)
          (operand->reg! (sl-branch-b term) R-t1)
          (emit! (branch-form (sl-branch-op term) R-t0 R-t1 true-l))
          (emit! (jump-form false-l))])]
      [(sl-ret? term)
       (define v (sl-ret-value term))
       (if v
           (operand->reg! v R-rv)
           (emit! (list 'li R-rv 0)))
       (emit! (list 'ld R-t0 R-sfp abi-scheme-frame-return-offset))
       (emit! (list 'ld R-t1 R-sfp abi-scheme-frame-parent-offset))
       (emit! (branch-form 'beq R-t1 R-zero underflow-helper))
       (emit! (list 'add R-sfp R-seg R-t1))
       (emit! (list 'jalr R-zero R-t0 0))]
      [(sl-tailcall? term) (emit-dynamic-tailcall! term)]
      [(sl-tailcall-direct? term) (emit-direct-tailcall! term)]
      [else
       (error 'emit-scheme-program "unsupported located terminator in ~a: ~s"
              id term)]))

  ;; Emit function start label before blocks.  Runtime functions also get
  ;; their source-level label alias (e.g. sc_gc_alloc_raw).
  (emit! (list 'label (fn-start-label id)))
  (when (symbol? id)
    (emit! (list 'label id)))
  ;; Emit blocks in order.
  (for ([b (in-vector (sl-function-blocks fn))])
    (emit! (list 'label (sl-block-label b)))
    (for ([inst (in-vector (sl-block-instrs b))])
      (emit-instr! inst))
    (emit-terminator! (sl-block-term b)))

  ;; Deferred stubs (call overflow + alloc slow paths) in deterministic order.
  (for ([thunk (in-list (reverse deferred-rev))])
    (thunk))
  (emit! (list 'label (fn-end-label id)))

  ;; Every safepoint site (call return point or alloc slow-stub resume PC) must
  ;; have emitted exactly one code label (used as resume_pc / return_pc).
  (unless (and (= (hash-count emitted-sites) (hash-count site-map))
               (for/and ([s (in-hash-keys site-map)])
                 (hash-has-key? emitted-sites s)))
    (error 'emit-scheme-program
           "site emission mismatch in ~a: assign ~a emitted ~a"
           id (hash-count site-map) (hash-count emitted-sites)))

  (reverse out-rev))

;; ---------------------------------------------------------------------------
;; scheme v2 metadata emission (design/scheme-gc.md §4/§5/§9)

(define (site-kind-code-int kind)
  (case kind
    [(call) abi-gc-info-site-kind-call-return]
    [(alloc) abi-gc-info-site-kind-alloc-slow-resume]
    [(capture) abi-gc-info-site-kind-continuation-capture]
    [else (error 'emit-scheme-program "unknown site kind ~s" kind)]))

(define (scheme-live-mask-words live-slots slot-count slot-classes)
  (define nwords (live-mask-word-count slot-count))
  (define words (make-vector nwords 0))
  (for ([slot (in-list live-slots)])
    (unless (and (exact-nonnegative-integer? slot) (< slot slot-count))
      (error 'emit-scheme-program
             "live slot ~a out of range 0..~a" slot (sub1 slot-count)))
    (when (eq? (vector-ref slot-classes slot) 'raw)
      (error 'emit-scheme-program
             "live_mask sets raw slot ~a" slot))
    (define w (quotient slot 64))
    (define b (modulo slot 64))
    (vector-set! words w
                 (bitwise-ior (vector-ref words w)
                              (arithmetic-shift 1 b))))
  (vector->list words))

(define (scheme-function-metadata lf)
  (define fn (located-function-function lf))
  (define id (sl-function-id fn))
  (define nparams (located-function-nparams lf))
  (define frame-size (located-function-frame-size lf))
  (define slot-count (located-function-slot-count lf))
  (define slot-classes (located-function-slot-classes lf))
  (define site-map (located-function-site-map lf))
  (unless (= frame-size (scheme-frame-size-for-slots slot-count))
    (error 'emit-scheme-program
           "frame size ~a != align16(24 + 8*~a) in ~a"
           frame-size slot-count id))
  (define param-label (param-slots-label-name id))
  (define code-desc-label (code-desc-label-name id))
  (define code-desc-name-label (code-desc-name-label-name id))
  (define param-offsets
    (for/list ([i (in-range nparams)])
      (abi-scheme-frame-slot-offset i)))

  (define site-ids (sort (hash-keys site-map) <))
  (define site-data
    (for/list ([site (in-list site-ids)])
      (define info (hash-ref site-map site))
      (define live-mask-label (scheme-live-mask-label-name id site))
      (define gc-info-label (scheme-gc-info-label-name id site))
      (define mask-words
        (scheme-live-mask-words (sl-site-info-live-slots info)
                                slot-count slot-classes))
      (define site-kind
        (site-kind-code-int (sl-site-info-kind info)))
      (define mask-items
        (append
         (list (list 'align 8)
               (cons 'label live-mask-label))
         (if (null? mask-words)
             (list (list 'b64 0))
             (for/list ([w (in-list mask-words)]) (list 'b64 w)))))
      (define gc-info-items
        (list
         (list 'align 8)
         (cons 'label gc-info-label)
         (list 'b64 live-mask-label)  ; +0 live_mask_ptr
         (list 'b64 slot-count)       ; +8 slot_count
         (list 'b64 site-kind)        ; +16 site_kind
         (list 'b64 (list (sl-site-info-label info))) ; +24 resume_pc
         (list 'b64 0)                ; +32 reserved
         (list 'b64 0)))              ; +40 reserved
      (list (append mask-items gc-info-items)
            (list gc-info-label live-mask-label))))

  (define param-items
    (append
     (list (list 'align 8)
           (cons 'label param-label))
     (if (null? param-offsets)
         (list (list 'b64 0))
         (for/list ([off (in-list param-offsets)]) (list 'b64 off)))))
  (define code-desc-items
    (list
     (list 'align 8)
     (cons 'label code-desc-label)
     (list 'b64 (list (sl-entry-label id)))
     (list 'b64 frame-size)
     (list 'b64 nparams)
     (list 'b64 param-label)
     (list 'b64 0)                 ; reserved
     (list 'b64 0)                 ; reserved
     (list 'b64 code-desc-name-label)
     (list 'b64 0)))               ; reserved (no frame-layout pointer)
  (define code-desc-name-items
    (list
     (list 'align 8)
     (cons 'label code-desc-name-label)
     (list 'utf-stringz (symbol->string id))))

  (define items
    (append
     param-items
     code-desc-name-items
     code-desc-items
     (append* (for/list ([sd (in-list site-data)]) (car sd)))))
  (define labels
    (append
     (list param-label code-desc-name-label code-desc-label)
     (append* (for/list ([sd (in-list site-data)]) (cadr sd)))))
  (list items labels))

;; ---------------------------------------------------------------------------
;; program / image assembly

(define (emit-scheme-program program)
  (unless (located-program? program)
    (error 'emit-scheme-program
           "expected located-program (S2 assign output), got ~s" program))
  (define space-bytes (current-scheme-semispace-bytes))
  (unless (and (exact-positive-integer? space-bytes)
               (zero? (modulo space-bytes 8))
               (<= space-bytes rv64-scheme-semispace-bytes))
    (error 'emit-scheme-program
           "invalid semispace size ~s (must be 8-byte aligned, <= ~s)"
           space-bytes rv64-scheme-semispace-bytes))
  (define heap-a-start rv64-scheme-heap-a-start)
  (define heap-a-end (+ heap-a-start space-bytes))
  (define heap-b-start heap-a-end)
  (define heap-b-end (+ heap-b-start space-bytes))

  (define functions (located-program-functions program))
  (define fn-info
    (for/hash ([lf (in-vector functions)])
      (define fn (located-function-function lf))
      (define fid (sl-function-id fn))
      (values fid
              (list (located-function-frame-size lf)
                    (sl-entry-label fid)
                    (located-function-nparams lf)))))
  ;; Runtime helper metadata from the srt bundle.
  (define srt-bundle (load-srt-bundle))
  (define helpers (srt-bundle-helpers srt-bundle))
  (define max-gc-stack (- rv64-segment-size abi-segment-first-frame-offset))
  (for ([(name helper) (in-hash helpers)])
    (define budget (srt-helper-budget helper))
    (when (> budget max-gc-stack)
      (error 'emit-scheme-program
             "runtime helper ~a stack budget ~a exceeds segment capacity ~a"
             name budget max-gc-stack)))

  (define body-items
    (append*
     (for/list ([lf (in-vector functions)])
       (emit-function lf fn-info helpers))))

  (define function-metadata
    (for/list ([lf (in-vector functions)])
      (scheme-function-metadata lf)))
  (define fn-rodata-items
    (append*
     (for/list ([m (in-list function-metadata)] [fi (in-naturals)])
       (define items (car m))
       ;; The first rich-data run must start with a label; the rodata segment
       ;; itself is already 8-byte aligned.
       (if (and (zero? fi)
                (pair? items)
                (equal? (car items) '(align 8)))
           (cdr items)
           items))))
  (define fn-rodata-labels
    (append* (for/list ([m (in-list function-metadata)]) (cadr m))))

  (define rodata-items
    (append fn-rodata-items
            (scheme-type-desc->rich-data)))
  (define rodata-labels
    (append fn-rodata-labels
            (scheme-type-desc-labels)))

  ;; Global/constant/extra root tables in data segment (design/scheme-gc.md §1.3).
  (define globals (located-program-globals program))
  (define globals-rich
    (append
     (list (list 'align 8)
           (list 'label 'sc_globals_start))
     (if (zero? (vector-length globals))
         (list (list 'b64 abi-immediate-undefined))
         (append*
          (for/list ([g (in-vector globals)])
            (list (cons 'label (global-chain (sl-global-id g)))
                  (list 'b64 abi-immediate-undefined)))))
     (list (list 'label 'sc_globals_end))))
  (define constants-rich
    (list (list 'align 8)
          (list 'label 'sc_constants_start)
          (list 'b64 abi-immediate-undefined)
          (list 'label 'sc_constants_end)))
  (define extra-roots-rich
    (list (list 'align 8)
          (list 'label 'sc_extra_roots_start)
          (list 'b64 abi-immediate-undefined)
          (list 'label 'sc_extra_roots_end)))
  (define runtime-roots-rich
    (list (list 'align 8)
          (list 'label 'sc_runtime_roots_start)
          (list 'b64 abi-immediate-undefined)
          (list 'label 'sc_runtime_roots_end)))
  (define data-rich-data
    (append globals-rich constants-rich extra-roots-rich runtime-roots-rich))
  (define data-labels
    (append
     (list (list 'sc_globals_start))
     (for/list ([g (in-vector globals)])
       (global-chain (sl-global-id g)))
     (list (list 'sc_globals_end)
           (list 'sc_constants_start)
           (list 'sc_constants_end)
           (list 'sc_extra_roots_start)
           (list 'sc_extra_roots_end)
           (list 'sc_runtime_roots_start)
           (list 'sc_runtime_roots_end))))

  (define cursor-chain (segment-cursor-chain))
  (define free-chain (segment-free-chain))
  (define scratch-chain (runtime-scratch-chain))
  (define context-chain (list 'sc_context))
  (define bss-items
    (list (list 'align 8)
          (cons 'label cursor-chain)
          (list 'reserve 8)
          (cons 'label free-chain)
          (list 'reserve 8)
          (cons 'label scratch-chain)
          (list 'reserve runtime-scratch-bytes)
          (cons 'label context-chain)
          (list 'reserve abi-scheme-context-bytes)))
  (define bss-labels
    (list cursor-chain free-chain scratch-chain context-chain))

  (define start-fn (located-program-start-fn program))
  (define start-frame-size
    (for/first ([lf (in-vector functions)]
                #:when (eq? (sl-function-id
                             (located-function-function lf))
                            start-fn))
      (located-function-frame-size lf)))
  (define boot-used
    (+ rv64-scheme-boot-initial-sfp-offset (or start-frame-size 0)))
  (define boot-label 'sc_boot)
  (define finish-label 'sc_finish)
  (define halt-label 'sc_halt)

  (define boot-items
    `((label ,boot-label)
      ;; boot stack segment + sentinel frames
      (li ,R-t0 ,rv64-boot-stack-address)
      (sd ,abi-segment-link-offset ,R-t0 ,R-zero)
      (sd ,abi-segment-owner-offset ,R-t0 ,R-zero)
      (li ,R-t1 ,rv64-boot-stack-limit)
      (sd ,abi-segment-limit-offset ,R-t0 ,R-t1)
      (li ,R-t1 ,boot-used)
      (sd ,abi-segment-used-offset ,R-t0 ,R-t1)
      (li ,R-t1 ,abi-segment-flag-bottom)
      (sd ,abi-segment-flags-offset ,R-t0 ,R-t1)
      (sd ,abi-segment-ur-ret-addr-offset ,R-t0 ,R-zero)
      (sd ,abi-segment-ur-parent-sfp-offset ,R-t0 ,R-zero)
      (sd ,abi-segment-reserved-offset ,R-t0 ,R-zero)
      ;; two sentinel frames with 24B scheme headers (return_pc=finish,
      ;; return_gc_info=0).  The older frame has parent_offset=0; the active
      ;; boot frame points back to it so returns/underflow reach sc_finish.
      (la-pcrel ,R-t2 ,(list finish-label))
      (sd ,rv64-scheme-boot-first-frame-offset ,R-t0 ,R-t2)
      (sd ,rv64-scheme-boot-first-frame-parent-offset ,R-t0 ,R-zero)
      (sd ,rv64-scheme-boot-first-frame-return-gc-info-offset ,R-t0 ,R-zero)
      (li ,R-t1 ,rv64-scheme-boot-first-frame-offset)
      (sd ,rv64-scheme-boot-initial-sfp-offset ,R-t0 ,R-t2)
      (sd ,rv64-scheme-boot-initial-parent-offset ,R-t0 ,R-t1)
      (sd ,rv64-scheme-boot-initial-return-gc-info-offset ,R-t0 ,R-zero)
      (addi ,R-seg ,R-t0 0)
      (li ,R-t1 ,rv64-boot-stack-limit)
      (add ,R-slim ,R-seg ,R-t1)
      (addi ,R-sfp ,R-t0 ,rv64-scheme-boot-initial-sfp-offset)

      ;; scheme context + semispace A/B
      (la-pcrel ,R-ctx (sc_context))
      (li ,R-t0 ,heap-a-start)
      (li ,R-t1 ,heap-a-end)
      (li ,R-t2 ,heap-b-start)
      (li ,R-t3 ,heap-b-end)
      (sd ,abi-ctx-from-start-offset ,R-ctx ,R-t0)
      (sd ,abi-ctx-from-end-offset ,R-ctx ,R-t1)
      (sd ,abi-ctx-to-start-offset ,R-ctx ,R-t2)
      (sd ,abi-ctx-to-end-offset ,R-ctx ,R-t3)
      (addi ,R-ap ,R-t0 0)
      (addi ,R-lim ,R-t1 0)

      ;; root tables
      (la-pcrel ,R-t0 (sc_globals_start))
      (la-pcrel ,R-t1 (sc_globals_end))
      (sd ,abi-ctx-globals-start-offset ,R-ctx ,R-t0)
      (sd ,abi-ctx-globals-end-offset ,R-ctx ,R-t1)
      (la-pcrel ,R-t0 (sc_constants_start))
      (la-pcrel ,R-t1 (sc_constants_end))
      (sd ,abi-ctx-constants-start-offset ,R-ctx ,R-t0)
      (sd ,abi-ctx-constants-end-offset ,R-ctx ,R-t1)
      (la-pcrel ,R-t0 (sc_extra_roots_start))
      (la-pcrel ,R-t1 (sc_extra_roots_end))
      (sd ,abi-ctx-extra-roots-start-offset ,R-ctx ,R-t0)
      (sd ,abi-ctx-extra-roots-end-offset ,R-ctx ,R-t1)
      (la-pcrel ,R-t0 (sc_runtime_roots_start))
      (la-pcrel ,R-t1 (sc_runtime_roots_end))
      (sd ,abi-ctx-runtime-roots-start-offset ,R-ctx ,R-t0)
      (sd ,abi-ctx-runtime-roots-end-offset ,R-ctx ,R-t1)

      ;; type descriptor table
      (la-pcrel ,R-t0 ,(type-desc-table-label))
      (sd ,abi-ctx-type-desc-table-offset ,R-ctx ,R-t0)

      ;; context value roots start as undefined immediate; gc counter 0
      (li ,R-t0 ,abi-immediate-undefined)
      (sd ,abi-ctx-symbol-table-offset ,R-ctx ,R-t0)
      (sd ,abi-ctx-current-exception-offset ,R-ctx ,R-t0)
      (sd ,abi-ctx-current-parameters-offset ,R-ctx ,R-t0)
      (sd ,abi-ctx-gc-count-offset ,R-ctx ,R-zero)

      ;; segment arena cursor + dead-segment free list
      (li ,R-t0 ,rv64-segment-arena-start)
      (la-pcrel ,R-t1 (sc_runtime segment_cursor))
      (sd 0 ,R-t1 ,R-t0)
      (la-pcrel ,R-t1 (sc_runtime segment_free))
      (sd 0 ,R-t1 ,R-zero)
      ,(jump-form (sl-entry-label start-fn))))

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
      (li ,R-rv ,abi-exit-type)
      ,(jump-form halt-label)
      (label ,trap-arity)
      (li ,R-rv ,abi-exit-arity)
      ,(jump-form halt-label)
      (label ,trap-overflow)
      (li ,R-rv ,abi-exit-arithmetic-overflow)
      ,(jump-form halt-label)
      (label ,trap-alloc)
      (li ,R-rv ,abi-exit-alloc-exhausted)
      ,(jump-form halt-label)
      (label ,trap-heap-corrupt)
      (li ,R-rv ,abi-exit-heap-corrupt)
      ,(jump-form halt-label)
      (label ,trap-invalid-tag)
      (li ,R-rv ,abi-exit-invalid-tag)
      ,(jump-form halt-label)))

  (define overflow-ok-l 'sc_stack_overflow_ok)
  (define overflow-free-l 'sc_stack_overflow_free)
  (define overflow-items
    `((label ,overflow-helper)
      ;; Reuse a dead arena segment when available.
      (la-pcrel ,R-t0 (sc_runtime segment_free))
      (ld ,R-t1 ,R-t0 0)
      ,(branch-form 'beq R-t1 R-zero overflow-free-l)
      (ld ,R-t2 ,R-t1 ,abi-segment-free-next-offset)
      (sd 0 ,R-t0 ,R-t2)
      (jalr ,R-zero ,R-t4 0)
      (label ,overflow-free-l)
      ;; Otherwise bump the arena cursor.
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
      ;; Retire the old segment into the arena free list.
      (la-pcrel ,R-t1 (sc_runtime segment_free))
      (ld ,R-t4 ,R-t1 0)
      (sd ,abi-segment-free-next-offset ,R-seg ,R-t4)
      (sd 0 ,R-t1 ,R-seg)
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
  ;; Scheme emission does not produce source-map anchors yet; the shared
  ;; machine image assembler takes the same 9-field asm-program record.
  (asm-program program-items rodata-items defined-labels rodata-labels
               data-rich-data data-labels bss-items bss-labels #()))
