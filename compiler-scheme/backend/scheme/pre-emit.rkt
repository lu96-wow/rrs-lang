#lang racket/base

;; Pre-RA scheme LIR -> typed pcode + metadata (GC/safepoints preplanned).
;;
;; Values use fixed-size home loads/stores; control transfers are short typed
;; forms.  Safepoint-live vregs are forced to preplanned frame slots so site
;; live-masks are fixed before layout/RA and save-map is always empty.

(provide (struct-out scheme-emit-unit)
         (struct-out scheme-prelayout-program)
         emit-scheme-prelayout-program
         scheme-function-metadata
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
         "../../../compiler/backend/rv64/ir.rkt"
         "../../../compiler/backend/rv64/convert.rkt"
         "lir.rkt"
         "pre-frame.rkt")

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
(define trap-no-prompt 'sc_trap_no_prompt)
(define trap-result-arity 'sc_trap_result_arity)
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
(define (frame-counter-chain) (list 'sc_runtime 'frame_counter))

;; Raw scratch slots in the scheme bss area (never part of GC root ranges).
(define scratch-capture-total-offset 0)
(define scratch-resume-cont-offset 8)
(define scratch-resume-value-offset 16)
(define scratch-scheme-seg-offset 24)
(define scratch-scheme-sfp-offset 32)
(define scratch-scheme-slim-offset 40)
;; S4.2 mark query / call/tailcall temporary scratch (no GC while live).
(define scratch-mark-key-offset 48)
(define scratch-mark-none-offset 56)
(define scratch-mark-frame-offset 64)
(define scratch-mark-seg-offset 72)
(define scratch-mark-aux-offset 80)
(define scratch-call-seg-offset 88)
(define scratch-call-frame-offset 96)
(define scratch-call-codedesc-offset 104)
(define scratch-tail-mark-offset 112)
(define scratch-tail-id-offset 120)
(define scratch-prompt-seg-offset 128)
;; S4.2 abort truncation output: target seg/sfp/pc plus delivered value.
(define scratch-abort-out-offset 136)
(define scratch-abort-out-sfp-offset (+ scratch-abort-out-offset 8))
(define scratch-abort-out-pc-offset (+ scratch-abort-out-offset 16))
(define scratch-abort-value-offset 160)
;; Delimited/composable apply plan + output scratch area.  The relative layout
;; is documented with sc_plan_get/sc_plan_set! in runtime/srt/gc.srt.
(define scratch-apply-base 168)
(define scratch-apply-target-seg-offset scratch-apply-base)
(define scratch-apply-target-sfp-offset (+ scratch-apply-base 8))
(define scratch-apply-target-pc-offset (+ scratch-apply-base 16))
(define scratch-apply-target-prompt-offset (+ scratch-apply-base 24))
(define scratch-apply-target-winders-offset (+ scratch-apply-base 32))
;; Pre-spliced dynamic roots passed by the 4-arg apply primitives.
(define scratch-apply-state-prompt-offset (+ scratch-apply-base 240))
(define scratch-apply-state-winders-offset (+ scratch-apply-base 248))
;; S4.3 variadic call/tailcall + mark-set collection scratch.
(define scratch-tail-nparams-offset 424)
(define scratch-marks-bundle-offset 432)
(define scratch-marks-count-offset 440)
(define scratch-marks-idx-offset 448)
(define scratch-marks-tag-offset 456)
(define scratch-marks-size-offset 464)
(define scratch-marks-info-offset 472)
(define scratch-alloc-count-offset 480)
(define scratch-alloc-size-offset 488)
(define runtime-scratch-bytes 512)

;; ---------------------------------------------------------------------------
;; pcode units

(struct scheme-emit-unit
  (kind
   name
   code
   frame-plan)        ; shared L2 frame-layout-plan
  #:transparent)

(struct scheme-prelayout-program
  (units
   code
   metadata-functions   ; list of (fn . plan) for post-RA metadata emission
   rodata-rich-data
   defined-labels
   rodata-labels
   data-rich-data
   data-labels
   bss-items
   bss-labels
   source-map)
  #:transparent)

(define (emitted-item->pitem it)
  (if (pitem? it) it (external-item->pitem it)))

(define (raw-items->unit-code items)
  (define pitems (for/list ([it (in-list items)]) (emitted-item->pitem it)))
  (define-values (heads rest)
    (let loop ([xs pitems] [acc '()])
      (cond
        [(and (pair? xs) (plabel? (car xs)))
         (loop (cdr xs) (cons (plabel-path (car xs)) acc))]
        [else (values (reverse acc) xs)])))
  (pcode (list (pblock heads rest)) '()))

(define (scheme-pcode-defined-labels code)
  ;; Scheme historically exposes single-name code labels as symbols.
  (for/list ([path (in-list
                    (append*
                     (for/list ([b (in-list (pcode-blocks code))])
                       (append
                        (for/list ([lbl (in-list (pblock-labels b))]) lbl)
                        (for/list ([it (in-list (pblock-items b))]
                                   #:when (plabel? it))
                          (plabel-path it))))))])
    (if (and (pair? path) (null? (cdr path)))
        (car path)
        path)))

;; ---------------------------------------------------------------------------
;; function emitter

(define (emit-function fn plan fn-info helpers)
  (define id (sl-function-id fn))
  (define nparams (sl-function-nparams fn))
  (define site-map (scheme-pre-frame-plan-site-map plan))
  (define (fn-pv vid) (scheme-pvreg-for-vreg plan vid))
  (define (frame-size-item key reg) (pframesize key reg))
  (define gc-helper (hash-ref helpers 'sc_gc_alloc_raw))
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
    (emit! (list 'label (sl-site-info-label info)))
    ;; Explicit pcode safepoint barrier; L5 derives the live slot set itself.
    (emit! (psafepoint site (sl-site-info-kind info))))

  (define (site-info site) (hash-ref site-map site))

  (define (site-gc-info-label site)
    (scheme-gc-info-label-name id site))

  (define (slot-off idx) (scheme-frame-slot-offset idx))

  ;; Operand helpers -------------------------------------------------------
  (define (operand->reg! o reg)
    (cond
      [(sl-vreg? o)
       (emit! (phome-load (fn-pv (sl-vreg-id o)) reg))]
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
      [(sl-vreg? dst)
       (emit! (phome-store (fn-pv (sl-vreg-id dst)) reg))]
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

  (define (emit-check-char! reg)
    (emit! (list 'andi R-t2 reg abi-tag-mask))
    (emit! (list 'li R-t3 abi-tag-char))
    (emit! (branch-form 'bne R-t2 R-t3 trap-type)))

  (define (emit-check-mutable! reg)
    (emit! (list 'ld R-t1 reg 0))
    (emit! (list 'srli R-t1 R-t1 abi-object-header-flags-shift))
    (emit! (list 'andi R-t1 R-t1 abi-object-flag-immutable))
    (emit! (branch-form 'bne R-t1 R-zero trap-type)))

  (define (emit-tag-predicate! tag dst)
    ;; Operation input is already in R-t0.
    (emit! (list 'andi R-t2 R-t0 abi-tag-mask))
    (emit! (list 'li R-t3 tag))
    (emit! (list 'sub R-t2 R-t2 R-t3))
    (emit! (list 'sltiu R-t2 R-t2 1))
    (emit-tag-bool-dst! dst))

  (define (emit-object-type-predicate! type-name dst)
    ;; Operation input is already in R-t0.
    (define false-l (fresh-label 'otpred-false))
    (emit! (list 'li R-t2 abi-immediate-false))
    (emit! (list 'andi R-t3 R-t0 abi-tag-mask))
    (emit! (branch-form 'bne R-t3 R-zero false-l))
    (emit! (list 'ld R-t1 R-t0 0))
    (emit! (list 'srli R-t1 R-t1 abi-object-header-type-shift))
    (emit! (list 'li R-t3 #xffffff))
    (emit! (list 'and R-t1 R-t1 R-t3))
    (emit! (list 'li R-t3 (abi-type-code type-name)))
    (emit! (branch-form 'bne R-t1 R-t3 false-l))
    (emit! (list 'li R-t2 abi-immediate-true))
    (emit! (list 'label false-l))
    (store-result! dst R-t2))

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
  (define (emit-set-new-seg-used-key! seg-reg key)
    (emit! (pframesize key R-t0))
    (emit! (list 'addi R-t0 R-t0 abi-segment-first-frame-offset))
    (emit! (list 'sd abi-segment-used-offset seg-reg R-t0)))

  ;; TMP-REG may equal neither SEG-REG nor FRAME-SIZE-REG and is clobbered.
  (define (emit-set-new-seg-used-reg! seg-reg frame-size-reg tmp-reg)
    (emit! (list 'li tmp-reg abi-segment-first-frame-offset))
    (emit! (list 'add tmp-reg tmp-reg frame-size-reg))
    (emit! (list 'sd abi-segment-used-offset seg-reg tmp-reg)))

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

  ;; Runtime/GC helper frames live on the dedicated runtime stack, never on the
  ;; scheme segmented active stack.  Save scheme seg/sfp/slim in raw scratch
  ;; slots, build the 24B helper frame at the fixed runtime-stack base, switch
  ;; to the runtime stack, jump to the srt helper, and restore the scheme stack
  ;; registers at RET-L after the helper returns through its nonzero sentinel
  ;; parent offset (avoiding sc_stack_underflow on the runtime stack).
  (define (emit-restore-scheme-stack!)
    (emit! (list 'la-pcrel R-t0 (runtime-scratch-chain)))
    (emit! (list 'ld R-seg R-t0 scratch-scheme-seg-offset))
    (emit! (list 'ld R-sfp R-t0 scratch-scheme-sfp-offset))
    (emit! (list 'ld R-slim R-t0 scratch-scheme-slim-offset)))

  (define (emit-helper-call! helper ret-l emit-args!)
    (define h-entry (srt-helper-link-label helper))
    ;; Build the helper frame on the runtime stack while scheme R-seg/R-sfp
    ;; still describe the caller safepoint frame (so EMIT-ARGS! can capture
    ;; caller_sfp/caller_seg).  return_gc_info is zero: runtime frames are not
    ;; scanned; GC/capture pass the explicit scheme safepoint arguments instead.
    (emit! (list 'li R-t2 (+ rv64-runtime-stack-address
                            rv64-runtime-helper-frame-offset)))
    (emit! (list 'la-pcrel R-t0 (list ret-l)))
    (emit! (list 'sd abi-scheme-frame-return-offset R-t2 R-t0))
    (emit! (list 'li R-t0 rv64-runtime-sentinel-offset))
    (emit! (list 'sd abi-scheme-frame-parent-offset R-t2 R-t0))
    (emit! (list 'sd abi-scheme-frame-return-gc-info-offset R-t2 R-zero))
    (emit-args! R-t2)
    ;; Save scheme stack registers without touching R-t2.
    (emit! (list 'la-pcrel R-t0 (runtime-scratch-chain)))
    (emit! (list 'sd scratch-scheme-seg-offset R-t0 R-seg))
    (emit! (list 'sd scratch-scheme-sfp-offset R-t0 R-sfp))
    (emit! (list 'sd scratch-scheme-slim-offset R-t0 R-slim))
    ;; Switch R-seg/R-slim/R-sfp to the runtime stack.
    (emit! (list 'li R-t0 rv64-runtime-stack-address))
    (emit! (list 'li R-t1 rv64-runtime-stack-limit))
    (emit! (list 'addi R-seg R-t0 0))
    (emit! (list 'addi R-slim R-t1 0))
    (emit! (list 'addi R-sfp R-t2 0))
    (emit! (pcall h-entry (label-chain-for ret-l)))
    (emit! (list 'label ret-l))
    (emit-restore-scheme-stack!))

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
    (define gcret-l (fresh-label 'agcret))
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
       ;; GC runs on the dedicated runtime stack; the caller scheme frame
       ;; stays put and is scanned explicitly via the raw safepoint arguments.
       (emit-helper-call!
        gc-helper gcret-l
        (lambda (base)
          ;; (size, caller_sfp, gc_info, caller_seg, ctx)
          (emit! (list 'li R-t0 size))
          (emit! (list 'sd (helper-param-offset 0) base R-t0))
          (emit! (list 'addi R-t0 R-sfp 0))
          (emit! (list 'sd (helper-param-offset 1) base R-t0))
          (emit! (list 'la-pcrel R-t0 (site-gc-info-label site)))
          (emit! (list 'sd (helper-param-offset 2) base R-t0))
          (emit! (list 'addi R-t0 R-seg 0))
          (emit! (list 'sd (helper-param-offset 3) base R-t0))
          (emit! (list 'addi R-t0 R-ctx 0))
          (emit! (list 'sd (helper-param-offset 4) base R-t0))))
       ;; Helper returned on the runtime stack; the scheme stack registers are
       ;; restored before reaching the site label.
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
       (emit! (jump-form init-l)))))

  (define (emit-alloc-dyn! inst)
    (define dst (sl-alloc-dyn-dst inst))
    (define type (sl-alloc-dyn-type inst))
    (define len (sl-alloc-dyn-len inst))
    (define fill (sl-alloc-dyn-fill inst))
    (define site (sl-alloc-dyn-site inst))
    (define info (site-info site))
    (define save-map (sl-site-info-save-map info))
    (define type-code (abi-type-code type))
    (define init-l (fresh-label 'dainit))
    (define slow-l (fresh-label 'daslow))
    (define gcret-l (fresh-label 'dagcret))
    (define fill-loop-l (fresh-label 'dafill))
    (define fill-done-l (fresh-label 'dafdone))
    ;; Decode and validate length (tagged fixnum -> raw count in R-t0).
    (operand->reg! len R-t0)
    (emit-check-fixnum! R-t0)
    (emit! (list 'srai R-t0 R-t0 abi-fixnum-shift))
    (emit! (branch-form 'blt R-t0 R-zero trap-type))
    ;; Validate fill before allocation (clobbers R-t1..R-t3).
    (cond
      [(eq? type 'utf-string)
       (operand->reg! fill R-t1)
       (emit-check-char! R-t1)]
      [(eq? type 'bytevector)
       (operand->reg! fill R-t1)
       (emit-check-fixnum! R-t1)
       (emit! (list 'srai R-t1 R-t1 abi-fixnum-shift))
       (emit! (list 'li R-t2 256))
       (emit! (branch-form 'bgeu R-t1 R-t2 trap-type))])
    (emit! (list 'la-pcrel R-t1 (runtime-scratch-chain)))
    (emit! (list 'sd scratch-alloc-count-offset R-t1 R-t0))
    ;; Raw byte size in R-t2.
    (case type
      [(vector)
       (emit! (list 'slli R-t2 R-t0 3))
       (emit! (list 'addi R-t2 R-t2 abi-vector-data-offset))]
      [(utf-string)
       (emit! (list 'slli R-t2 R-t0 2))
       (emit! (list 'addi R-t2 R-t2 abi-string-header-bytes))
       (emit! (list 'addi R-t2 R-t2 7))
       (emit! (list 'srli R-t2 R-t2 3))
       (emit! (list 'slli R-t2 R-t2 3))]
      [(bytevector)
       (emit! (list 'addi R-t2 R-t0 abi-bytevector-header-bytes))
       (emit! (list 'addi R-t2 R-t2 7))
       (emit! (list 'srli R-t2 R-t2 3))
       (emit! (list 'slli R-t2 R-t2 3))])
    (emit! (list 'sd scratch-alloc-size-offset R-t1 R-t2))
    ;; Fast path.
    (emit! (list 'addi R-t0 R-ap 0))
    (emit! (list 'add R-t2 R-t0 R-t2))
    (emit! (branch-form 'bltu R-lim R-t2 slow-l))
    (emit! (list 'label init-l))
    ;; Header: dynamic raw size = R-t2 - R-t0.
    (emit! (list 'sub R-t1 R-t2 R-t0))
    (emit! (list 'slli R-t1 R-t1 abi-object-header-size-shift))
    (emit! (list 'li R-t3 (arithmetic-shift type-code abi-object-header-type-shift)))
    (emit! (list 'or R-t1 R-t1 R-t3))
    (emit! (list 'sd 0 R-t0 R-t1))
    ;; Length word for string/bytevector.
    (when (memq type '(utf-string bytevector))
      (emit! (list 'la-pcrel R-t1 (runtime-scratch-chain)))
      (emit! (list 'ld R-t1 R-t1 scratch-alloc-count-offset))
      (emit! (list 'slli R-t1 R-t1 abi-fixnum-shift))
      (emit! (list 'ori R-t1 R-t1 abi-tag-fixnum))
      (emit! (list 'sd (if (eq? type 'utf-string)
                           abi-string-length-offset
                           abi-bytevector-length-offset)
                   R-t0 R-t1)))
    ;; Fill loop.
    (operand->reg! fill R-t1)
    (when (memq type '(utf-string bytevector))
      (emit! (list 'srai R-t1 R-t1 abi-fixnum-shift)))
    (emit! (list 'addi R-t3 R-t0
                 (case type
                   [(vector) abi-vector-data-offset]
                   [(utf-string) abi-string-data-offset]
                   [else abi-bytevector-data-offset])))
    (emit! (list 'la-pcrel R-t4 (runtime-scratch-chain)))
    (emit! (list 'ld R-t4 R-t4 scratch-alloc-count-offset))
    (emit! (list 'label fill-loop-l))
    (emit! (branch-form 'beq R-t4 R-zero fill-done-l))
    (case type
      [(vector) (emit! (list 'sd 0 R-t3 R-t1))]
      [(utf-string) (emit! (list 'sw 0 R-t3 R-t1))]
      [(bytevector) (emit! (list 'sb 0 R-t3 R-t1))])
    (emit! (list 'addi R-t3 R-t3
                 (case type [(vector) 8] [(utf-string) 4] [else 1])))
    (emit! (list 'addi R-t4 R-t4 -1))
    (emit! (branch-form 'bne R-t4 R-zero fill-loop-l))
    (emit! (list 'label fill-done-l))
    (emit! (list 'addi R-ap R-t2 0))
    (store-result! dst R-t0)
    ;; Slow path allocations via GC helper on runtime stack.
    (defer-stub!
     (lambda ()
       (emit! (list 'label slow-l))
       (emit-save-regs! save-map)
       (emit-helper-call!
        gc-helper gcret-l
        (lambda (base)
          (emit! (list 'la-pcrel R-t3 (runtime-scratch-chain)))
          (emit! (list 'ld R-t0 R-t3 scratch-alloc-size-offset))
          (emit! (list 'sd (helper-param-offset 0) base R-t0))
          (emit! (list 'addi R-t0 R-sfp 0))
          (emit! (list 'sd (helper-param-offset 1) base R-t0))
          (emit! (list 'la-pcrel R-t0 (site-gc-info-label site)))
          (emit! (list 'sd (helper-param-offset 2) base R-t0))
          (emit! (list 'addi R-t0 R-seg 0))
          (emit! (list 'sd (helper-param-offset 3) base R-t0))
          (emit! (list 'addi R-t0 R-ctx 0))
          (emit! (list 'sd (helper-param-offset 4) base R-t0))))
       (emit-site-label! site)
       (emit-restore-regs! save-map)
       (emit! (list 'addi R-t0 R-rv 0))
       (emit! (list 'la-pcrel R-t1 (runtime-scratch-chain)))
       (emit! (list 'ld R-t2 R-t1 scratch-alloc-size-offset))
       (emit! (list 'add R-ap R-t0 R-t2))
       (emit! (list 'addi R-t2 R-ap 0))
       (emit! (list 'ld R-lim R-ctx abi-ctx-from-end-offset))
       (emit! (jump-form init-l)))))

  ;; S4.2 hidden frame slots: mark_map at slot nparams, frame_id at nparams+1.
  (define (hidden-mark-slot-offset np)
    (+ abi-scheme-frame-header-bytes
       (* 8 (+ np abi-frame-mark-slot-delta))))
  (define (hidden-id-slot-offset np)
    (+ abi-scheme-frame-header-bytes
       (* 8 (+ np abi-frame-frame-id-slot-delta))))

  ;; Initialize hidden slots for a newly created non-tail callee frame.
  ;; Preserves BASE-REG; clobbers the three distinct temp registers.
  (define (emit-init-new-frame-hidden-const! base t-a t-b t-c np)
    (emit! (list 'la-pcrel t-a (frame-counter-chain)))
    (emit! (list 'ld t-b t-a 0))
    (emit! (list 'li t-c abi-immediate-null))
    (emit! (list 'sd (hidden-mark-slot-offset np) base t-c))
    (emit! (list 'sd (hidden-id-slot-offset np) base t-b))
    (emit! (list 'addi t-b t-b 8))
    (emit! (list 'sd 0 t-a t-b)))

  ;; Same for a runtime-nparams target (code-desc in CODEDESC-REG); preserves
  ;; BASE-REG and CODEDESC-REG.
  (define (emit-init-new-frame-hidden-dynamic! base codedesc t-a t-b t-c)
    (emit! (list 'ld t-c codedesc abi-code-desc-nparam-offset))
    (emit! (list 'slli t-c t-c 3))
    (emit! (list 'addi t-b t-c abi-scheme-frame-header-bytes))
    (emit! (list 'add t-c base t-b))              ; mark_map address
    (emit! (list 'la-pcrel t-a (frame-counter-chain)))
    (emit! (list 'ld t-b t-a 0))                  ; fresh frame_id
    (emit! (list 'sd 8 t-c t-b))                  ; frame_id at mark+8
    (emit! (list 'addi t-b t-b 8))
    (emit! (list 'sd 0 t-a t-b))                  ; counter += 8
    (emit! (list 'li t-b abi-immediate-null))
    (emit! (list 'sd 0 t-c t-b)))                 ; mark_map = null

  ;; Tail calls reuse the same continuation frame: copy saved mark_map/frame_id
  ;; into the target frame's hidden slots.  Preserves BASE-REG.
  (define (emit-install-saved-tail-hidden! base t-a t-b np)
    (emit! (list 'la-pcrel t-a (runtime-scratch-chain)))
    (emit! (list 'ld t-b t-a scratch-tail-mark-offset))
    (emit! (list 'sd (hidden-mark-slot-offset np) base t-b))
    (emit! (list 'ld t-b t-a scratch-tail-id-offset))
    (emit! (list 'sd (hidden-id-slot-offset np) base t-b)))

  ;; Runtime-nparams variant used by dynamic tailcalls: target nparams was
  ;; saved to scratch-tail-nparams; hidden slots are mark at np and id at np+1.
  (define (emit-install-saved-tail-hidden-dynamic! base t-a t-b)
    (emit! (list 'la-pcrel t-a (runtime-scratch-chain)))
    (emit! (list 'ld t-b t-a scratch-tail-nparams-offset))
    (emit! (list 'slli t-b t-b 3))
    (emit! (list 'addi t-b t-b
                 (+ abi-scheme-frame-header-bytes
                    (* 8 abi-frame-mark-slot-delta))))
    (emit! (list 'add t-b base t-b))
    (emit! (list 'ld t-a t-a scratch-tail-mark-offset))
    (emit! (list 'sd 0 t-b t-a))
    (emit! (list 'la-pcrel t-a (runtime-scratch-chain)))
    (emit! (list 'ld t-a t-a scratch-tail-id-offset))
    (emit! (list 'sd 8 t-b t-a)))

  ;; Variadic targets expect tagged argc at slot nparam-2.  No-op for normal
  ;; closures (arity flags = 0).  Preserves BASE and CODEDESC; clobbers T-A/T-B.
  (define (emit-store-argc-slot! base codedesc t-a t-b argc)
    (define skip (fresh-label 'noargc))
    (emit! (list 'ld t-a codedesc abi-code-desc-arity-flags-offset))
    (emit! (branch-form 'beq t-a R-zero skip))
    (emit! (list 'ld t-a codedesc abi-code-desc-nparam-offset))
    (emit! (list 'slli t-a t-a 3))
    (emit! (list 'addi t-a t-a 8)) ; 24 + 8*(nparam-2) = 8*nparam + 8
    (emit! (list 'add t-b base t-a))
    (emit! (list 'li t-a (scheme-make-fixnum argc)))
    (emit! (list 'sd 0 t-b t-a))
    (emit! (list 'label skip)))

  ;; Scan the current continuation for the first mark-map entry matching key.
  ;; Frames are walked from current to bottom using the frame header's
  ;; return_gc_info (whose +32 aux_base locates the caller's hidden mark slot).
  ;; The scan stops before a prompt-boundary frame (site_kind=6), at a zero
  ;; gc_info, or at the bottom segment.  Raw scratch slots hold the scan state;
  ;; this primitive cannot allocate or trigger GC, so they need no roots.
  (define (emit-current-mark-set-first! args dst)
    (define (arg i) (vector-ref args i))
    (define frame-loop (fresh-label 'mframe))
    (define mark-loop (fresh-label 'mmark))
    (define mark-next (fresh-label 'mnext))
    (define next-frame (fresh-label 'mcaller))
    (define cross-seg (fresh-label 'mcross))
    (define no-mark (fresh-label 'mnone))
    (define done-mark (fresh-label 'mdone))
    (emit! (list 'la-pcrel R-t1 (runtime-scratch-chain)))
    (operand->reg! (arg 0) R-t0)
    (emit! (list 'sd scratch-mark-key-offset R-t1 R-t0))
    (operand->reg! (arg 1) R-t0)
    (emit! (list 'sd scratch-mark-none-offset R-t1 R-t0))
    (emit! (list 'sd scratch-mark-frame-offset R-t1 R-sfp))
    (emit! (list 'sd scratch-mark-seg-offset R-t1 R-seg))
    (emit! (list 'li R-t0 nparams))
    (emit! (list 'sd scratch-mark-aux-offset R-t1 R-t0))
    ;; Read the current frame's hidden mark_map (slot aux_base = nparams).
    (emit! (list 'label frame-loop))
    (emit! (list 'la-pcrel R-t0 (runtime-scratch-chain)))
    (emit! (list 'ld R-t1 R-t0 scratch-mark-frame-offset))
    (emit! (list 'ld R-t2 R-t0 scratch-mark-aux-offset))
    (emit! (list 'slli R-t2 R-t2 3))
    (emit! (list 'addi R-t2 R-t2 abi-scheme-frame-header-bytes))
    (emit! (list 'add R-t1 R-t1 R-t2))
    (emit! (list 'ld R-t1 R-t1 0))          ; mark_map or null
    (emit! (list 'li R-t2 abi-immediate-null))
    (emit! (branch-form 'beq R-t1 R-t2 next-frame))
    ;; Walk the per-frame mark chain (keys are unique per frame).
    (emit! (list 'label mark-loop))
    (emit! (list 'ld R-t2 R-t1 abi-mark-key-offset))
    (emit! (list 'ld R-t3 R-t0 scratch-mark-key-offset))
    (emit! (branch-form 'bne R-t2 R-t3 mark-next))
    (emit! (list 'ld R-t2 R-t1 abi-mark-val-offset))
    (store-result! dst R-t2)
    (emit! (jump-form done-mark))
    (emit! (list 'label mark-next))
    (emit! (list 'ld R-t1 R-t1 abi-mark-next-offset))
    (emit! (list 'li R-t2 abi-immediate-null))
    (emit! (branch-form 'beq R-t1 R-t2 next-frame))
    (emit! (jump-form mark-loop))
    ;; Advance to the caller frame.
    (emit! (list 'label next-frame))
    (emit! (list 'la-pcrel R-t0 (runtime-scratch-chain)))
    (emit! (list 'ld R-t1 R-t0 scratch-mark-frame-offset))
    (emit! (list 'ld R-t2 R-t0 scratch-mark-seg-offset))
    (emit! (list 'ld R-t3 R-t1 abi-scheme-frame-return-gc-info-offset))
    (emit! (list 'ld R-t4 R-t1 abi-scheme-frame-parent-offset))
    (emit! (branch-form 'beq R-t4 R-zero cross-seg))
    ;; Same-segment caller: reject a missing or prompt-boundary caller info
    ;; before reading its hidden mark slot.
    (emit! (list 'add R-t1 R-t2 R-t4))
    (emit! (branch-form 'beq R-t3 R-zero no-mark))
    (emit! (list 'ld R-t4 R-t3 abi-gc-info-site-kind-offset))
    (emit! (list 'li R-t2 abi-gc-info-site-kind-prompt-boundary))
    (emit! (branch-form 'beq R-t4 R-t2 no-mark))
    (emit! (list 'sd scratch-mark-frame-offset R-t0 R-t1))
    (emit! (list 'ld R-t4 R-t3 abi-gc-info-aux-base-offset))
    (emit! (list 'sd scratch-mark-aux-offset R-t0 R-t4))
    (emit! (jump-form frame-loop))
    ;; Cross-segment caller through the active segment's underflow record.
    (emit! (list 'label cross-seg))
    (emit! (branch-form 'beq R-t3 R-zero no-mark))
    (emit! (list 'ld R-t4 R-t3 abi-gc-info-site-kind-offset))
    (emit! (list 'li R-t1 abi-gc-info-site-kind-prompt-boundary))
    (emit! (branch-form 'beq R-t4 R-t1 no-mark))
    (emit! (list 'ld R-t4 R-t2 abi-segment-flags-offset))
    (emit! (list 'andi R-t4 R-t4 abi-segment-flag-bottom))
    (emit! (branch-form 'bne R-t4 R-zero no-mark))
    (emit! (list 'ld R-t4 R-t2 abi-segment-link-offset))
    (emit! (branch-form 'beq R-t4 R-zero no-mark))
    (emit! (list 'ld R-t1 R-t2 abi-segment-ur-parent-sfp-offset))
    (emit! (list 'add R-t1 R-t4 R-t1))
    (emit! (list 'sd scratch-mark-frame-offset R-t0 R-t1))
    (emit! (list 'sd scratch-mark-seg-offset R-t0 R-t4))
    (emit! (list 'ld R-t4 R-t3 abi-gc-info-aux-base-offset))
    (emit! (list 'sd scratch-mark-aux-offset R-t0 R-t4))
    (emit! (jump-form frame-loop))
    (emit! (list 'label no-mark))
    (emit! (list 'la-pcrel R-t0 (runtime-scratch-chain)))
    (emit! (list 'ld R-t2 R-t0 scratch-mark-none-offset))
    (store-result! dst R-t2)
    (emit! (list 'label done-mark)))

  ;; --------------------------------------------------------------------
  ;; Continuation mark-set collection (S4.3): walk active frames from the
  ;; current frame down to the nearest prompt barrier whose prompt tag is
  ;; target-tag, skipping other tags.  The walk is emitted twice (count then
  ;; fill) around a dynamic-size values bundle allocation.  Raw scratch holds
  ;; only raw pointers/indices; the movable target tag is kept in the live
  ;; operand/root across GC and reloaded before the fill walk.
  (define (emit-marks-scan! prefix on-mark!)
    (define (lab tag) (fresh-label (string->symbol (format "~a-~a" prefix tag))))
    (define frame-loop (lab 'frame))
    (define mark-loop (lab 'mark))
    (define next-frame (lab 'next))
    (define cross-seg (lab 'cross))
    (define barrier-caller (lab 'barrier))
    (define barrier-cross (lab 'barrier-cross))
    (define barrier-check (lab 'barrier-check))
    (define done (lab 'done))
    (emit! (list 'la-pcrel R-t0 (runtime-scratch-chain)))
    (emit! (list 'addi R-t1 R-sfp 0))
    (emit! (list 'sd scratch-mark-frame-offset R-t0 R-t1))
    (emit! (list 'addi R-t1 R-seg 0))
    (emit! (list 'sd scratch-mark-seg-offset R-t0 R-t1))
    (emit! (list 'li R-t1 nparams))
    (emit! (list 'sd scratch-mark-aux-offset R-t0 R-t1))
    (emit! (list 'label frame-loop))
    (emit! (list 'la-pcrel R-t0 (runtime-scratch-chain)))
    (emit! (list 'ld R-t1 R-t0 scratch-mark-frame-offset))
    (emit! (list 'ld R-t2 R-t0 scratch-mark-aux-offset))
    (emit! (list 'slli R-t2 R-t2 3))
    (emit! (list 'addi R-t2 R-t2
                 (+ abi-scheme-frame-header-bytes
                    (* 8 abi-frame-mark-slot-delta))))
    (emit! (list 'add R-t1 R-t1 R-t2))
    (emit! (list 'ld R-t1 R-t1 0))
    (emit! (list 'li R-t2 abi-immediate-null))
    (emit! (branch-form 'beq R-t1 R-t2 next-frame))
    (emit! (list 'label mark-loop))
    (emit! (list 'ld R-t0 R-t1 abi-mark-next-offset))
    (on-mark!)
    (emit! (list 'addi R-t1 R-t0 0))
    (emit! (list 'li R-t2 abi-immediate-null))
    (emit! (branch-form 'bne R-t1 R-t2 mark-loop))
    (emit! (list 'label next-frame))
    (emit! (list 'la-pcrel R-t0 (runtime-scratch-chain)))
    (emit! (list 'ld R-t1 R-t0 scratch-mark-frame-offset))
    (emit! (list 'ld R-t2 R-t0 scratch-mark-seg-offset))
    (emit! (list 'ld R-t3 R-t1 abi-scheme-frame-return-gc-info-offset))
    (emit! (branch-form 'beq R-t3 R-zero done))
    (emit! (list 'sd scratch-marks-info-offset R-t0 R-t3))
    (emit! (list 'ld R-t4 R-t1 abi-scheme-frame-parent-offset))
    (emit! (list 'sd scratch-mark-aux-offset R-t0 R-t4))
    (emit! (list 'ld R-t1 R-t3 abi-gc-info-site-kind-offset))
    (emit! (list 'li R-t4 abi-gc-info-site-kind-prompt-boundary))
    (emit! (branch-form 'beq R-t1 R-t4 barrier-caller))
    ;; ordinary caller frame
    (emit! (list 'la-pcrel R-t0 (runtime-scratch-chain)))
    (emit! (list 'ld R-t4 R-t0 scratch-mark-aux-offset))
    (emit! (branch-form 'beq R-t4 R-zero cross-seg))
    (emit! (list 'ld R-t1 R-t0 scratch-mark-frame-offset))
    (emit! (list 'ld R-t2 R-t0 scratch-mark-seg-offset))
    (emit! (list 'add R-t1 R-t2 R-t4))
    (emit! (list 'sd scratch-mark-frame-offset R-t0 R-t1))
    (emit! (list 'ld R-t3 R-t0 scratch-marks-info-offset))
    (emit! (list 'ld R-t4 R-t3 abi-gc-info-aux-base-offset))
    (emit! (list 'sd scratch-mark-aux-offset R-t0 R-t4))
    (emit! (jump-form frame-loop))
    ;; cross-segment caller through active segment underflow record
    (emit! (list 'label cross-seg))
    (emit! (list 'la-pcrel R-t0 (runtime-scratch-chain)))
    (emit! (list 'ld R-t2 R-t0 scratch-mark-seg-offset))
    (emit! (list 'ld R-t4 R-t2 abi-segment-flags-offset))
    (emit! (list 'andi R-t4 R-t4 abi-segment-flag-bottom))
    (emit! (branch-form 'bne R-t4 R-zero done))
    (emit! (list 'ld R-t4 R-t2 abi-segment-link-offset))
    (emit! (branch-form 'beq R-t4 R-zero done))
    (emit! (list 'ld R-t1 R-t2 abi-segment-ur-parent-sfp-offset))
    (emit! (list 'add R-t1 R-t4 R-t1))
    (emit! (list 'sd scratch-mark-frame-offset R-t0 R-t1))
    (emit! (list 'sd scratch-mark-seg-offset R-t0 R-t4))
    (emit! (list 'ld R-t3 R-t0 scratch-marks-info-offset))
    (emit! (list 'ld R-t4 R-t3 abi-gc-info-aux-base-offset))
    (emit! (list 'sd scratch-mark-aux-offset R-t0 R-t4))
    (emit! (jump-form frame-loop))
    ;; caller is a prompt barrier: match its prompt tag or skip the barrier
    (emit! (list 'label barrier-caller))
    (emit! (list 'la-pcrel R-t0 (runtime-scratch-chain)))
    (emit! (list 'ld R-t4 R-t0 scratch-mark-aux-offset))
    (emit! (list 'ld R-t2 R-t0 scratch-mark-seg-offset))
    (emit! (branch-form 'beq R-t4 R-zero barrier-cross))
    (emit! (list 'ld R-t1 R-t0 scratch-mark-frame-offset))
    (emit! (list 'add R-t1 R-t2 R-t4))
    (emit! (list 'addi R-t3 R-t2 0))
    (emit! (jump-form barrier-check))
    (emit! (list 'label barrier-cross))
    (emit! (list 'ld R-t4 R-t2 abi-segment-link-offset))
    (emit! (branch-form 'beq R-t4 R-zero done))
    (emit! (list 'ld R-t1 R-t2 abi-segment-ur-parent-sfp-offset))
    (emit! (list 'add R-t1 R-t4 R-t1))
    (emit! (list 'addi R-t3 R-t4 0))
    (emit! (list 'label barrier-check))
    (emit! (list 'ld R-t2 R-t1 abi-prompt-barrier-prompt-offset))
    (emit! (list 'ld R-t2 R-t2 abi-prompt-tag-offset))
    (emit! (list 'la-pcrel R-t0 (runtime-scratch-chain)))
    (emit! (list 'ld R-t4 R-t0 scratch-marks-tag-offset))
    (emit! (branch-form 'beq R-t2 R-t4 done))
    ;; different tag: skip barrier frame and continue at barrier's caller
    (emit! (list 'sd scratch-mark-frame-offset R-t0 R-t1))
    (emit! (list 'sd scratch-mark-seg-offset R-t0 R-t3))
    (emit! (jump-form next-frame))
    (emit! (list 'label done)))

  (define (emit-current-marks-bundle! tag dst site)
    (define info (site-info site))
    (define save-map (sl-site-info-save-map info))
    (define init-l (fresh-label 'mbinit))
    (define slow-l (fresh-label 'mbslow))
    (define gcret-l (fresh-label 'mbgcret))
    ;; Initialize raw scratch: target tag, count=0, index=0.
    (emit! (list 'la-pcrel R-t0 (runtime-scratch-chain)))
    (operand->reg! tag R-t1)
    (emit! (list 'sd scratch-marks-tag-offset R-t0 R-t1))
    (emit! (list 'sd scratch-marks-count-offset R-t0 R-zero))
    (emit! (list 'sd scratch-marks-idx-offset R-t0 R-zero))
    ;; Pass 1: count all mark nodes on the way to the matching barrier.
    (emit-marks-scan!
     "mbcount"
     (lambda ()
       (emit! (list 'la-pcrel R-t2 (runtime-scratch-chain)))
       (emit! (list 'ld R-t3 R-t2 scratch-marks-count-offset))
       (emit! (list 'addi R-t3 R-t3 1))
       (emit! (list 'sd scratch-marks-count-offset R-t2 R-t3))))
    ;; size = 16 + 16*count
    (emit! (list 'la-pcrel R-t0 (runtime-scratch-chain)))
    (emit! (list 'ld R-t1 R-t0 scratch-marks-count-offset))
    (emit! (list 'slli R-t1 R-t1 4))
    (emit! (list 'addi R-t1 R-t1 abi-values-header-bytes))
    (emit! (list 'sd scratch-marks-size-offset R-t0 R-t1))
    ;; Fast allocation path: t0=base, t2=end.
    (emit! (list 'addi R-t0 R-ap 0))
    (emit! (list 'la-pcrel R-t1 (runtime-scratch-chain)))
    (emit! (list 'ld R-t2 R-t1 scratch-marks-size-offset))
    (emit! (list 'add R-t2 R-t0 R-t2))
    (emit! (branch-form 'bltu R-lim R-t2 slow-l))
    (emit! (list 'label init-l))
    ;; Write object header from actual size (t2 - t0).
    (emit! (list 'sub R-t1 R-t2 R-t0))
    (emit! (list 'slli R-t1 R-t1 abi-object-header-size-shift))
    (emit! (list 'li R-t3 (arithmetic-shift (abi-type-code 'mark-set)
                                            abi-object-header-type-shift)))
    (emit! (list 'or R-t1 R-t1 R-t3))
    (emit! (list 'sd 0 R-t0 R-t1))
    ;; Raw count at +8; save bundle base; advance ap to end (t2).
    (emit! (list 'la-pcrel R-t3 (runtime-scratch-chain)))
    (emit! (list 'ld R-t4 R-t3 scratch-marks-count-offset))
    (emit! (list 'slli R-t4 R-t4 1)) ; alternating key/val payload words
    (emit! (list 'sd abi-values-count-offset R-t0 R-t4))
    (emit! (list 'sd scratch-marks-bundle-offset R-t3 R-t0))
    (emit! (list 'addi R-ap R-t2 0))
    ;; Reload target tag (may have moved during GC) and clear fill index.
    (operand->reg! tag R-t0)
    (emit! (list 'la-pcrel R-t1 (runtime-scratch-chain)))
    (emit! (list 'sd scratch-marks-tag-offset R-t1 R-t0))
    (emit! (list 'sd scratch-marks-idx-offset R-t1 R-zero))
    ;; Pass 2: fill payload values now that the bundle is allocated.
    (emit-marks-scan!
     "mbfill"
     (lambda ()
       (emit! (list 'la-pcrel R-t2 (runtime-scratch-chain)))
       (emit! (list 'ld R-t3 R-t2 scratch-marks-idx-offset))
       (emit! (list 'ld R-t4 R-t2 scratch-marks-bundle-offset))
       (emit! (list 'slli R-t3 R-t3 4))
       (emit! (list 'add R-t4 R-t4 R-t3))
       (emit! (list 'ld R-t2 R-t1 abi-mark-key-offset))
       (emit! (list 'sd abi-values-data-offset R-t4 R-t2))
       (emit! (list 'ld R-t2 R-t1 abi-mark-val-offset))
       (emit! (list 'sd (+ abi-values-data-offset 8) R-t4 R-t2))
       (emit! (list 'la-pcrel R-t2 (runtime-scratch-chain)))
       (emit! (list 'ld R-t3 R-t2 scratch-marks-idx-offset))
       (emit! (list 'addi R-t3 R-t3 1))
       (emit! (list 'sd scratch-marks-idx-offset R-t2 R-t3))))
    (emit! (list 'la-pcrel R-t1 (runtime-scratch-chain)))
    (emit! (list 'ld R-t2 R-t1 scratch-marks-bundle-offset))
    (store-result! dst R-t2)
    (defer-stub!
     (lambda ()
       (emit! (list 'label slow-l))
       (emit-save-regs! save-map)
       (emit-helper-call!
        gc-helper gcret-l
        (lambda (base)
          (emit! (list 'la-pcrel R-t3 (runtime-scratch-chain)))
          (emit! (list 'ld R-t0 R-t3 scratch-marks-size-offset))
          (emit! (list 'sd (helper-param-offset 0) base R-t0))
          (emit! (list 'addi R-t0 R-sfp 0))
          (emit! (list 'sd (helper-param-offset 1) base R-t0))
          (emit! (list 'la-pcrel R-t0 (site-gc-info-label site)))
          (emit! (list 'sd (helper-param-offset 2) base R-t0))
          (emit! (list 'addi R-t0 R-seg 0))
          (emit! (list 'sd (helper-param-offset 3) base R-t0))
          (emit! (list 'addi R-t0 R-ctx 0))
          (emit! (list 'sd (helper-param-offset 4) base R-t0))))
       (emit-site-label! site)
       (emit-restore-regs! save-map)
       (emit! (list 'addi R-t0 R-rv 0))
       (emit! (list 'la-pcrel R-t1 (runtime-scratch-chain)))
       (emit! (list 'ld R-t2 R-t1 scratch-marks-size-offset))
       (emit! (list 'add R-t2 R-t0 R-t2))
       (emit! (list 'addi R-ap R-t2 0))
       (emit! (list 'ld R-lim R-ctx abi-ctx-from-end-offset))
       (emit! (jump-form init-l)))))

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
      [(eq? op '%get-current-prompt)
       (unless (zero? argc)
         (error 'emit-scheme-program "%get-current-prompt expects 0 args"))
       (emit! (list 'ld R-t0 R-ctx abi-ctx-current-prompt-offset))
       (store-result! dst R-t0)]
      [(eq? op '%set-current-prompt!)
       (unless (= argc 1)
         (error 'emit-scheme-program "%set-current-prompt! expects 1 arg"))
       (operand->reg! (arg 0) R-t0)
       (emit! (list 'sd abi-ctx-current-prompt-offset R-ctx R-t0))
       (emit! (list 'li R-t0 abi-immediate-unspecified))
       (store-result! dst R-t0)]
      [(eq? op '%get-current-winders)
       (unless (zero? argc)
         (error 'emit-scheme-program "%get-current-winders expects 0 args"))
       (emit! (list 'ld R-t0 R-ctx abi-ctx-current-winders-offset))
       (store-result! dst R-t0)]
      [(eq? op '%set-current-winders!)
       (unless (= argc 1)
         (error 'emit-scheme-program "%set-current-winders! expects 1 arg"))
       (operand->reg! (arg 0) R-t0)
       (emit! (list 'sd abi-ctx-current-winders-offset R-ctx R-t0))
       (emit! (list 'li R-t0 abi-immediate-unspecified))
       (store-result! dst R-t0)]
      [(memq op '(%prompt-tag %prompt-handler %prompt-parent
                  %prompt-outer-k %prompt-entry-winders
                  %mark-key %mark-val %mark-next
                  %winder-before %winder-after %winder-origin))
       (unless (= argc 1)
         (error 'emit-scheme-program "~a expects 1 arg" op))
       (define type-name
         (cond
           [(memq op '(%prompt-tag %prompt-handler %prompt-parent
                       %prompt-outer-k %prompt-entry-winders)) 'prompt]
           [(memq op '(%mark-key %mark-val %mark-next)) 'mark]
           [else 'winder]))
       (define offset
         (cond
           [(eq? op '%prompt-tag) abi-prompt-tag-offset]
           [(eq? op '%prompt-handler) abi-prompt-handler-offset]
           [(eq? op '%prompt-parent) abi-prompt-parent-offset]
           [(eq? op '%prompt-outer-k) abi-prompt-outer-k-offset]
           [(eq? op '%prompt-entry-winders) abi-prompt-entry-winders-offset]
           [(eq? op '%mark-key) abi-mark-key-offset]
           [(eq? op '%mark-val) abi-mark-val-offset]
           [(eq? op '%mark-next) abi-mark-next-offset]
           [(eq? op '%winder-before) abi-winder-before-offset]
           [(eq? op '%winder-after) abi-winder-after-offset]
           [else abi-winder-origin-offset]))
       (operand->reg! (arg 0) R-t0)
       (emit-check-object-type! R-t0 type-name)
       (emit! (list 'ld R-t0 R-t0 offset))
       (store-result! dst R-t0)]
      [(eq? op '%winder-parent)
       (unless (= argc 1)
         (error 'emit-scheme-program "%winder-parent expects 1 arg"))
       (define null-l (fresh-label 'wparnull))
       (define done-l (fresh-label 'wpardone))
       (operand->reg! (arg 0) R-t0)
       (emit! (list 'li R-t1 abi-immediate-null))
       (emit! (branch-form 'beq R-t0 R-t1 null-l))
       (emit-check-object-type! R-t0 'winder)
       (emit! (list 'ld R-t0 R-t0 abi-winder-parent-offset))
       (store-result! dst R-t0)
       (emit! (jump-form done-l))
       (emit! (list 'label null-l))
       (emit! (list 'li R-t0 abi-immediate-null))
       (store-result! dst R-t0)
       (emit! (list 'label done-l))]
      [(eq? op '%winder-depth)
       (unless (= argc 1)
         (error 'emit-scheme-program "%winder-depth expects 1 arg"))
       (define zero-l (fresh-label 'wdep0))
       (define done-l (fresh-label 'wdepd))
       (operand->reg! (arg 0) R-t0)
       (emit! (list 'li R-t1 abi-immediate-null))
       (emit! (branch-form 'beq R-t0 R-t1 zero-l))
       (emit-check-object-type! R-t0 'winder)
       (emit! (list 'ld R-t0 R-t0 abi-winder-depth-offset))
       (emit! (list 'slli R-t0 R-t0 abi-fixnum-shift))
       (emit! (list 'ori R-t0 R-t0 abi-tag-fixnum))
       (store-result! dst R-t0)
       (emit! (jump-form done-l))
       (emit! (list 'label zero-l))
       (emit! (list 'li R-t0 (scheme-make-fixnum 0)))
       (store-result! dst R-t0)
       (emit! (list 'label done-l))]
      [(eq? op '%winder-compute-depth!)
       (unless (= argc 1)
         (error 'emit-scheme-program "%winder-compute-depth! expects 1 arg"))
       (define zero-l (fresh-label 'wdepth0))
       (define done-l (fresh-label 'wdepthd))
       (operand->reg! (arg 0) R-t0)
       (emit! (list 'ld R-t4 R-t0 abi-winder-parent-offset))
       (emit! (list 'li R-t2 abi-immediate-null))
       (emit! (branch-form 'beq R-t4 R-t2 zero-l))
       (emit-check-object-type! R-t4 'winder)
       (emit! (list 'ld R-t4 R-t4 abi-winder-depth-offset))
       (emit! (list 'addi R-t4 R-t4 1))
       (emit! (list 'sd abi-winder-depth-offset R-t0 R-t4))
       (emit! (jump-form done-l))
       (emit! (list 'label zero-l))
       (emit! (list 'li R-t4 1))
       (emit! (list 'sd abi-winder-depth-offset R-t0 R-t4))
       (emit! (list 'label done-l))
       (emit! (list 'li R-t0 abi-immediate-unspecified))
       (store-result! dst R-t0)]
      [(eq? op '%get-current-frame-marks)
       (unless (zero? argc)
         (error 'emit-scheme-program
                "%get-current-frame-marks expects 0 args"))
       (emit! (list 'ld R-t0 R-sfp (hidden-mark-slot-offset nparams)))
       (store-result! dst R-t0)]
      [(eq? op '%get-current-frame-id)
       (unless (zero? argc)
         (error 'emit-scheme-program
                "%get-current-frame-id expects 0 args"))
       (emit! (list 'ld R-t0 R-sfp (hidden-id-slot-offset nparams)))
       (store-result! dst R-t0)]
      [(eq? op '%set-current-frame-marks!)
       (unless (= argc 1)
         (error 'emit-scheme-program
                "%set-current-frame-marks! expects 1 arg"))
       (operand->reg! (arg 0) R-t0)
       (emit! (list 'sd (hidden-mark-slot-offset nparams) R-sfp R-t0))
       (emit! (list 'li R-t0 abi-immediate-unspecified))
       (store-result! dst R-t0)]
      [(memq op '(%continuation-winders %continuation-prompt-chain
                  %continuation-boundary-tag))
       (unless (= argc 1)
         (error 'emit-scheme-program "~a expects 1 arg" op))
       (operand->reg! (arg 0) R-t0)
       (emit-check-object-type! R-t0 'continuation)
       (emit! (list 'ld R-t0 R-t0
                    (case op
                      [(%continuation-winders)
                       abi-continuation-winders-offset]
                      [(%continuation-prompt-chain)
                       abi-continuation-prompt-chain-offset]
                      [else abi-continuation-boundary-tag-offset])))
       (store-result! dst R-t0)]
      [(eq? op '%current-mark-set-first)
       (unless (= argc 2)
         (error 'emit-scheme-program
                "%current-mark-set-first expects 2 args"))
       (emit-current-mark-set-first! args dst)]
      [(memq op '(%resume-delimited-continuation
                  %resume-composable-continuation
                  %apply-delimited-continuation
                  %apply-composable-continuation))
       (unless (or (= argc 2) (= argc 4))
         (error 'emit-scheme-program "~a expects 2 or 4 args" op))
       (emit-apply-continuation!
        args dst
        (if (memq op '(%resume-composable-continuation
                       %apply-composable-continuation))
            1 0))]
      [(eq? op '%abort-to-prompt)
       (unless (= argc 2)
         (error 'emit-scheme-program "%abort-to-prompt expects 2 args"))
       (emit-abort-to-prompt! args dst)]
      [(eq? op '%type-error)
       (unless (zero? argc)
         (error 'emit-scheme-program "%type-error expects 0 args"))
       (emit! (jump-form trap-type))]
      [(eq? op '%unspecified)
       (unless (zero? argc)
         (error 'emit-scheme-program "%unspecified expects 0 args"))
       (emit! (list 'li R-t0 abi-immediate-unspecified))
       (store-result! dst R-t0)]
      [(eq? op 'boolean?)
       (unless (= argc 1)
         (error 'emit-scheme-program "boolean? expects 1 arg"))
       (define true-l (fresh-label 'bool-true))
       (define done-l (fresh-label 'bool-done))
       (operand->reg! (arg 0) R-t0)
       (emit! (list 'li R-t2 abi-immediate-false))
       (emit! (branch-form 'beq R-t0 R-t2 true-l))
       (emit! (list 'li R-t2 abi-immediate-true))
       (emit! (branch-form 'beq R-t0 R-t2 true-l))
       (emit! (list 'li R-t2 abi-immediate-false))
       (emit! (jump-form done-l))
       (emit! (list 'label true-l))
       (emit! (list 'li R-t2 abi-immediate-true))
       (emit! (list 'label done-l))
       (store-result! dst R-t2)]
      [(eq? op 'fixnum?)
       (unless (= argc 1)
         (error 'emit-scheme-program "fixnum? expects 1 arg"))
       (operand->reg! (arg 0) R-t0)
       (emit-tag-predicate! abi-tag-fixnum dst)]
      [(eq? op 'char?)
       (unless (= argc 1)
         (error 'emit-scheme-program "char? expects 1 arg"))
       (operand->reg! (arg 0) R-t0)
       (emit-tag-predicate! abi-tag-char dst)]
      [(eq? op 'procedure?)
       (unless (= argc 1)
         (error 'emit-scheme-program "procedure? expects 1 arg"))
       (operand->reg! (arg 0) R-t0)
       (emit-object-type-predicate! 'closure dst)]
      [(eq? op 'char->integer)
       (unless (= argc 1)
         (error 'emit-scheme-program "char->integer expects 1 arg"))
       (operand->reg! (arg 0) R-t0)
       (emit-check-char! R-t0)
       (emit! (list 'srai R-t0 R-t0 abi-fixnum-shift))
       (emit! (list 'slli R-t0 R-t0 abi-fixnum-shift))
       (emit! (list 'ori R-t0 R-t0 abi-tag-fixnum))
       (store-result! dst R-t0)]
      [(eq? op 'integer->char)
       (unless (= argc 1)
         (error 'emit-scheme-program "integer->char expects 1 arg"))
       (operand->reg! (arg 0) R-t0)
       (emit-check-fixnum! R-t0)
       (emit! (list 'srai R-t0 R-t0 abi-fixnum-shift))
       (emit! (list 'li R-t2 #x110000))
       (emit! (branch-form 'bgeu R-t0 R-t2 trap-type))
       (emit! (list 'slli R-t0 R-t0 abi-tag-bits))
       (emit! (list 'ori R-t0 R-t0 abi-tag-char))
       (store-result! dst R-t0)]
      [(memq op '(char=? char<? char<=? char>? char>=?))
       (unless (= argc 2)
         (error 'emit-scheme-program "~a expects 2 args" op))
       (operand->reg! (arg 0) R-t0)
       (operand->reg! (arg 1) R-t1)
       (emit-check-char! R-t0)
       (emit-check-char! R-t1)
       (case op
         [(char=?) (emit! (list 'sub R-t2 R-t0 R-t1))
                   (emit! (list 'sltiu R-t2 R-t2 1))]
         [(char<?) (emit! (list 'slt R-t2 R-t0 R-t1))]
         [(char<=?) (emit! (list 'slt R-t2 R-t1 R-t0))
                    (emit! (list 'xori R-t2 R-t2 1))]
         [(char>?) (emit! (list 'slt R-t2 R-t1 R-t0))]
         [(char>=?) (emit! (list 'slt R-t2 R-t0 R-t1))
                    (emit! (list 'xori R-t2 R-t2 1))])
       (emit-tag-bool-dst! dst)]
      [(eq? op 'string?)
       (unless (= argc 1)
         (error 'emit-scheme-program "string? expects 1 arg"))
       (operand->reg! (arg 0) R-t0)
       (emit-object-type-predicate! 'utf-string dst)]
      [(eq? op 'string-length)
       (unless (= argc 1)
         (error 'emit-scheme-program "string-length expects 1 arg"))
       (operand->reg! (arg 0) R-t0)
       (emit-check-object-type! R-t0 'utf-string)
       (emit! (list 'ld R-t0 R-t0 abi-string-length-offset))
       (store-result! dst R-t0)]
      [(eq? op 'string-ref)
       (unless (= argc 2)
         (error 'emit-scheme-program "string-ref expects 2 args"))
       (operand->reg! (arg 0) R-t0)
       (emit-check-object-type! R-t0 'utf-string)
       (operand->reg! (arg 1) R-t1)
       (emit-check-fixnum! R-t1)
       (emit! (list 'srai R-t1 R-t1 abi-fixnum-shift))
       (emit! (list 'ld R-t2 R-t0 abi-string-length-offset))
       (emit! (list 'srai R-t2 R-t2 abi-fixnum-shift))
       (emit! (branch-form 'bgeu R-t1 R-t2 trap-type))
       (emit! (list 'slli R-t1 R-t1 2))
       (emit! (list 'add R-t0 R-t0 R-t1))
       (emit! (list 'lwu R-t0 R-t0 abi-string-data-offset))
       (emit! (list 'slli R-t0 R-t0 abi-tag-bits))
       (emit! (list 'ori R-t0 R-t0 abi-tag-char))
       (store-result! dst R-t0)]
      [(eq? op 'string-set!)
       (unless (= argc 3)
         (error 'emit-scheme-program "string-set! expects 3 args"))
       (operand->reg! (arg 0) R-t0)
       (emit-check-object-type! R-t0 'utf-string)
       (emit-check-mutable! R-t0)
       (operand->reg! (arg 1) R-t1)
       (emit-check-fixnum! R-t1)
       (emit! (list 'srai R-t1 R-t1 abi-fixnum-shift))
       (emit! (list 'ld R-t2 R-t0 abi-string-length-offset))
       (emit! (list 'srai R-t2 R-t2 abi-fixnum-shift))
       (emit! (branch-form 'bgeu R-t1 R-t2 trap-type))
       (operand->reg! (arg 2) R-t3)
       (emit! (list 'andi R-t4 R-t3 abi-tag-mask))
       (emit! (list 'li R-t2 abi-tag-char))
       (emit! (branch-form 'bne R-t4 R-t2 trap-type))
       (emit! (list 'srai R-t3 R-t3 abi-fixnum-shift))
       (emit! (list 'slli R-t1 R-t1 2))
       (emit! (list 'add R-t0 R-t0 R-t1))
       (emit! (list 'sw abi-string-data-offset R-t0 R-t3))
       (emit! (list 'li R-t0 abi-immediate-unspecified))
       (store-result! dst R-t0)]
      [(eq? op 'vector?)
       (unless (= argc 1)
         (error 'emit-scheme-program "vector? expects 1 arg"))
       (operand->reg! (arg 0) R-t0)
       (emit-object-type-predicate! 'vector dst)]
      [(eq? op 'vector-length)
       (unless (= argc 1)
         (error 'emit-scheme-program "vector-length expects 1 arg"))
       (operand->reg! (arg 0) R-t0)
       (emit-check-object-type! R-t0 'vector)
       (emit! (list 'ld R-t1 R-t0 0))
       (emit! (list 'srli R-t1 R-t1 abi-object-header-size-shift))
       (emit! (list 'srli R-t1 R-t1 3))
       (emit! (list 'addi R-t1 R-t1 -1))
       (emit! (list 'slli R-t1 R-t1 abi-fixnum-shift))
       (emit! (list 'ori R-t1 R-t1 abi-tag-fixnum))
       (store-result! dst R-t1)]
      [(eq? op 'vector-ref)
       (unless (= argc 2)
         (error 'emit-scheme-program "vector-ref expects 2 args"))
       (operand->reg! (arg 0) R-t0)
       (emit-check-object-type! R-t0 'vector)
       (operand->reg! (arg 1) R-t1)
       (emit-check-fixnum! R-t1)
       (emit! (list 'srai R-t1 R-t1 abi-fixnum-shift))
       (emit! (list 'ld R-t2 R-t0 0))
       (emit! (list 'srli R-t2 R-t2 abi-object-header-size-shift))
       (emit! (list 'srli R-t2 R-t2 3))
       (emit! (list 'addi R-t2 R-t2 -1))
       (emit! (branch-form 'bgeu R-t1 R-t2 trap-type))
       (emit! (list 'slli R-t1 R-t1 3))
       (emit! (list 'add R-t0 R-t0 R-t1))
       (emit! (list 'ld R-t0 R-t0 abi-vector-data-offset))
       (store-result! dst R-t0)]
      [(eq? op 'vector-set!)
       (unless (= argc 3)
         (error 'emit-scheme-program "vector-set! expects 3 args"))
       (operand->reg! (arg 0) R-t0)
       (emit-check-object-type! R-t0 'vector)
       (emit-check-mutable! R-t0)
       (operand->reg! (arg 1) R-t1)
       (emit-check-fixnum! R-t1)
       (emit! (list 'srai R-t1 R-t1 abi-fixnum-shift))
       (emit! (list 'ld R-t2 R-t0 0))
       (emit! (list 'srli R-t2 R-t2 abi-object-header-size-shift))
       (emit! (list 'srli R-t2 R-t2 3))
       (emit! (list 'addi R-t2 R-t2 -1))
       (emit! (branch-form 'bgeu R-t1 R-t2 trap-type))
       (operand->reg! (arg 2) R-t3)
       (emit! (list 'slli R-t1 R-t1 3))
       (emit! (list 'add R-t0 R-t0 R-t1))
       (emit! (list 'sd abi-vector-data-offset R-t0 R-t3))
       (emit! (list 'li R-t0 abi-immediate-unspecified))
       (store-result! dst R-t0)]
      [(eq? op 'bytevector?)
       (unless (= argc 1)
         (error 'emit-scheme-program "bytevector? expects 1 arg"))
       (operand->reg! (arg 0) R-t0)
       (emit-object-type-predicate! 'bytevector dst)]
      [(eq? op 'bytevector-length)
       (unless (= argc 1)
         (error 'emit-scheme-program "bytevector-length expects 1 arg"))
       (operand->reg! (arg 0) R-t0)
       (emit-check-object-type! R-t0 'bytevector)
       (emit! (list 'ld R-t0 R-t0 abi-bytevector-length-offset))
       (store-result! dst R-t0)]
      [(eq? op 'bytevector-u8-ref)
       (unless (= argc 2)
         (error 'emit-scheme-program "bytevector-u8-ref expects 2 args"))
       (operand->reg! (arg 0) R-t0)
       (emit-check-object-type! R-t0 'bytevector)
       (operand->reg! (arg 1) R-t1)
       (emit-check-fixnum! R-t1)
       (emit! (list 'srai R-t1 R-t1 abi-fixnum-shift))
       (emit! (list 'ld R-t2 R-t0 abi-bytevector-length-offset))
       (emit! (list 'srai R-t2 R-t2 abi-fixnum-shift))
       (emit! (branch-form 'bgeu R-t1 R-t2 trap-type))
       (emit! (list 'add R-t0 R-t0 R-t1))
       (emit! (list 'lbu R-t0 R-t0 abi-bytevector-data-offset))
       (emit! (list 'slli R-t0 R-t0 abi-fixnum-shift))
       (emit! (list 'ori R-t0 R-t0 abi-tag-fixnum))
       (store-result! dst R-t0)]
      [(eq? op 'bytevector-u8-set!)
       (unless (= argc 3)
         (error 'emit-scheme-program "bytevector-u8-set! expects 3 args"))
       (operand->reg! (arg 0) R-t0)
       (emit-check-object-type! R-t0 'bytevector)
       (emit-check-mutable! R-t0)
       (operand->reg! (arg 1) R-t1)
       (emit-check-fixnum! R-t1)
       (emit! (list 'srai R-t1 R-t1 abi-fixnum-shift))
       (emit! (list 'ld R-t2 R-t0 abi-bytevector-length-offset))
       (emit! (list 'srai R-t2 R-t2 abi-fixnum-shift))
       (emit! (branch-form 'bgeu R-t1 R-t2 trap-type))
       (operand->reg! (arg 2) R-t3)
       (emit! (list 'andi R-t4 R-t3 abi-tag-mask))
       (emit! (list 'li R-t2 abi-tag-fixnum))
       (emit! (branch-form 'bne R-t4 R-t2 trap-type))
       (emit! (list 'srai R-t3 R-t3 abi-fixnum-shift))
       (emit! (list 'li R-t2 256))
       (emit! (branch-form 'bgeu R-t3 R-t2 trap-type))
       (emit! (list 'add R-t0 R-t0 R-t1))
       (emit! (list 'sb abi-bytevector-data-offset R-t0 R-t3))
       (emit! (list 'li R-t0 abi-immediate-unspecified))
       (store-result! dst R-t0)]
      [(eq? op 'symbol?)
       (unless (= argc 1)
         (error 'emit-scheme-program "symbol? expects 1 arg"))
       (operand->reg! (arg 0) R-t0)
       (emit-tag-predicate! abi-tag-symbol dst)]
      [(eq? op '%symbol-id)
       (unless (= argc 1)
         (error 'emit-scheme-program "%symbol-id expects 1 arg"))
       (operand->reg! (arg 0) R-t0)
       (emit! (list 'andi R-t2 R-t0 abi-tag-mask))
       (emit! (list 'li R-t3 abi-tag-symbol))
       (emit! (branch-form 'bne R-t2 R-t3 trap-type))
       (emit! (list 'srai R-t0 R-t0 abi-tag-bits))
       (emit! (list 'slli R-t0 R-t0 abi-fixnum-shift))
       (emit! (list 'ori R-t0 R-t0 abi-tag-fixnum))
       (store-result! dst R-t0)]
      [(eq? op '%symbol-from-id)
       (unless (= argc 1)
         (error 'emit-scheme-program "%symbol-from-id expects 1 arg"))
       (operand->reg! (arg 0) R-t0)
       (emit-check-fixnum! R-t0)
       (emit! (list 'srai R-t0 R-t0 abi-fixnum-shift))
       (emit! (branch-form 'blt R-t0 R-zero trap-type))
       (emit! (list 'slli R-t0 R-t0 abi-tag-bits))
       (emit! (list 'ori R-t0 R-t0 abi-tag-symbol))
       (store-result! dst R-t0)]
      [(eq? op 'hash?)
       (unless (= argc 1)
         (error 'emit-scheme-program "hash? expects 1 arg"))
       (operand->reg! (arg 0) R-t0)
       (emit-object-type-predicate! 'hash dst)]
      [(memq op '(%hash-buckets %hash-count %hash-mode))
       (unless (= argc 1)
         (error 'emit-scheme-program "~a expects 1 arg" op))
       (operand->reg! (arg 0) R-t0)
       (emit-check-object-type! R-t0 'hash)
       (emit! (list 'ld R-t0 R-t0
                    (case op
                      [(%hash-buckets) abi-hash-buckets-offset]
                      [(%hash-count) abi-hash-count-offset]
                      [else abi-hash-mode-offset])))
       (store-result! dst R-t0)]
      [(eq? op '%hash-count-set!)
       (unless (= argc 2)
         (error 'emit-scheme-program "%hash-count-set! expects 2 args"))
       (operand->reg! (arg 0) R-t0)
       (emit-check-object-type! R-t0 'hash)
       (operand->reg! (arg 1) R-t1)
       (emit-check-fixnum! R-t1)
       (emit! (list 'sd abi-hash-count-offset R-t0 R-t1))
       (emit! (list 'li R-t0 abi-immediate-unspecified))
       (store-result! dst R-t0)]
      [(eq? op '%arity-error)
       (unless (zero? argc)
         (error 'emit-scheme-program "%arity-error expects 0 args"))
       (emit! (jump-form trap-arity))]
      [(eq? op '%single-value)
       (unless (= argc 1)
         (error 'emit-scheme-program "%single-value expects 1 arg"))
       (define pass-l (fresh-label 'sv-pass))
       (operand->reg! (arg 0) R-t0)
       (emit! (list 'andi R-t1 R-t0 abi-tag-mask))
       (emit! (branch-form 'bne R-t1 R-zero pass-l))
       (emit! (list 'ld R-t1 R-t0 0))
       (emit! (list 'srli R-t1 R-t1 abi-object-header-type-shift))
       (emit! (list 'li R-t2 #xffffff))
       (emit! (list 'and R-t1 R-t1 R-t2))
       (emit! (list 'li R-t2 (abi-type-code 'values)))
       (emit! (branch-form 'beq R-t1 R-t2 trap-result-arity))
       (emit! (list 'label pass-l))
       (store-result! dst R-t0)]
      [(eq? op '%values?)
       (unless (= argc 1)
         (error 'emit-scheme-program "%values? expects 1 arg"))
       (define not-values-l (fresh-label 'vh-false))
       (operand->reg! (arg 0) R-t0)
       (emit! (list 'li R-t2 abi-immediate-false))
       (emit! (list 'andi R-t3 R-t0 abi-tag-mask))
       (emit! (branch-form 'bne R-t3 R-zero not-values-l))
       (emit! (list 'ld R-t1 R-t0 0))
       (emit! (list 'srli R-t1 R-t1 abi-object-header-type-shift))
       (emit! (list 'li R-t3 #xffffff))
       (emit! (list 'and R-t1 R-t1 R-t3))
       (emit! (list 'li R-t3 (abi-type-code 'values)))
       (emit! (branch-form 'bne R-t1 R-t3 not-values-l))
       (emit! (list 'li R-t2 abi-immediate-true))
       (emit! (list 'label not-values-l))
       (store-result! dst R-t2)]
      [(eq? op '%values-count)
       (unless (= argc 1)
         (error 'emit-scheme-program "%values-count expects 1 arg"))
       (operand->reg! (arg 0) R-t0)
       (emit-check-object-type! R-t0 'values)
       (emit! (list 'ld R-t0 R-t0 abi-values-count-offset))
       (emit! (list 'slli R-t0 R-t0 abi-tag-bits))
       (emit! (list 'ori R-t0 R-t0 abi-tag-fixnum))
       (store-result! dst R-t0)]
      [(eq? op '%values-ref)
       (unless (= argc 2)
         (error 'emit-scheme-program "%values-ref expects 2 args"))
       (operand->reg! (arg 0) R-t0)
       (emit-check-object-type! R-t0 'values)
       (operand->reg! (arg 1) R-t1)
       (emit-check-fixnum! R-t1)
       (emit! (list 'srai R-t1 R-t1 abi-fixnum-shift))
       (emit! (list 'ld R-t2 R-t0 abi-values-count-offset))
       (emit! (branch-form 'bgeu R-t1 R-t2 trap-type))
       (emit! (list 'slli R-t1 R-t1 3))
       (emit! (list 'add R-t0 R-t0 R-t1))
       (emit! (list 'ld R-t0 R-t0 abi-values-data-offset))
       (store-result! dst R-t0)]
      [(eq? op '%mark-set?)
       (unless (= argc 1)
         (error 'emit-scheme-program "%mark-set? expects 1 arg"))
       (define not-ms-l (fresh-label 'ms-false))
       (operand->reg! (arg 0) R-t0)
       (emit! (list 'li R-t2 abi-immediate-false))
       (emit! (list 'andi R-t3 R-t0 abi-tag-mask))
       (emit! (branch-form 'bne R-t3 R-zero not-ms-l))
       (emit! (list 'ld R-t1 R-t0 0))
       (emit! (list 'srli R-t1 R-t1 abi-object-header-type-shift))
       (emit! (list 'li R-t3 #xffffff))
       (emit! (list 'and R-t1 R-t1 R-t3))
       (emit! (list 'li R-t3 (abi-type-code 'mark-set)))
       (emit! (branch-form 'bne R-t1 R-t3 not-ms-l))
       (emit! (list 'li R-t2 abi-immediate-true))
       (emit! (list 'label not-ms-l))
       (store-result! dst R-t2)]
      [(eq? op '%mark-set-count)
       (unless (= argc 1)
         (error 'emit-scheme-program "%mark-set-count expects 1 arg"))
       (operand->reg! (arg 0) R-t0)
       (emit-check-object-type! R-t0 'mark-set)
       (emit! (list 'ld R-t0 R-t0 abi-values-count-offset))
       (emit! (list 'slli R-t0 R-t0 abi-tag-bits))
       (emit! (list 'ori R-t0 R-t0 abi-tag-fixnum))
       (store-result! dst R-t0)]
      [(eq? op '%mark-set-ref)
       (unless (= argc 2)
         (error 'emit-scheme-program "%mark-set-ref expects 2 args"))
       (operand->reg! (arg 0) R-t0)
       (emit-check-object-type! R-t0 'mark-set)
       (operand->reg! (arg 1) R-t1)
       (emit-check-fixnum! R-t1)
       (emit! (list 'srai R-t1 R-t1 abi-fixnum-shift))
       (emit! (list 'ld R-t2 R-t0 abi-values-count-offset))
       (emit! (branch-form 'bgeu R-t1 R-t2 trap-type))
       (emit! (list 'slli R-t1 R-t1 3))
       (emit! (list 'add R-t0 R-t0 R-t1))
       (emit! (list 'ld R-t0 R-t0 abi-values-data-offset))
       (store-result! dst R-t0)]
      [(eq? op '%no-matching-prompt)
       (unless (zero? argc)
         (error 'emit-scheme-program "%no-matching-prompt expects 0 args"))
       (emit! (jump-form trap-no-prompt))]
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
    (define exact-l (fresh-label 'argexact))
    (define ok-l (fresh-label 'argok))
    (emit-save-regs! save-map)
    ;; t0=callee, t1=code-desc
    (operand->reg! callee R-t0)
    (emit! (list 'ld R-t1 R-t0 abi-closure-code-desc-offset))
    (emit! (list 'ld R-t2 R-t1 abi-code-desc-nparam-offset))
    (emit! (list 'ld R-t3 R-t1 abi-code-desc-arity-flags-offset))
    (emit! (branch-form 'beq R-t3 R-zero exact-l))
    ;; Variadic: 1+argc >= min-nparam and 1+argc <= nparam-2.
    (emit! (list 'ld R-t4 R-t1 abi-code-desc-min-nparam-offset))
    (emit! (list 'li R-t3 (+ abi-nparam-self argc)))
    (emit! (branch-form 'bltu R-t3 R-t4 trap-arity))
    (emit! (list 'li R-t3 (+ 2 argc)))
    (emit! (branch-form 'bltu R-t2 R-t3 trap-arity))
    (emit! (jump-form ok-l))
    (emit! (list 'label exact-l))
    (emit! (list 'li R-t3 (+ abi-nparam-self argc)))
    (emit! (branch-form 'bne R-t2 R-t3 trap-arity))
    (emit! (list 'label ok-l))
    (emit! (list 'ld R-t2 R-t1 abi-code-desc-frame-size-offset))
    (emit! (frame-size-item id R-t3))
    (emit! (list 'add R-t4 R-sfp R-t3))      ; new frame base
    (emit! (list 'add R-t3 R-t4 R-t2))       ; frame end
    (emit! (branch-form 'bltu R-slim R-t3 ovf-l))
    (emit-store-argc-slot! R-t4 R-t1 R-t2 R-t3 argc)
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
    ;; New continuation frame: initialize hidden mark_map/frame_id slots.
    (emit-init-new-frame-hidden-dynamic! R-t4 R-t1 R-t0 R-t2 R-t3)
    ;; seg.used = max(seg.used, new_frame_base + target_frame_size - seg)
    (emit! (list 'ld R-t2 R-t1 abi-code-desc-frame-size-offset))
    (emit! (list 'ld R-t0 R-t1 abi-code-desc-entry-offset))
    (emit! (list 'sub R-t3 R-t4 R-seg))
    (emit! (list 'add R-t3 R-t3 R-t2))
    (emit-raise-seg-used! R-t3)
    (emit! (list 'addi R-sfp R-t4 0))
    (emit! (pcall-indirect R-t0 (label-chain-for ret-l)))
    (emit-site-label! site)
    (emit-restore-regs! save-map)
    (store-result! dst R-rv)
    (defer-stub!
     (lambda ()
       (emit! (list 'label ovf-l))
       (emit! (list 'la-pcrel R-t4 (list cont-l)))
       (emit! (pcall overflow-helper (label-chain-for cont-l)))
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
       ;; Preserve new segment/frame/code-desc across hidden-slot init.
       (emit! (list 'la-pcrel R-t3 (runtime-scratch-chain)))
       (emit! (list 'sd scratch-call-seg-offset R-t3 R-t1))
       (emit! (list 'sd scratch-call-frame-offset R-t3 R-t2))
       (emit! (list 'sd scratch-call-codedesc-offset R-t3 R-t0))
       (emit! (list 'ld R-t4 R-t3 scratch-call-frame-offset))
       (emit! (list 'ld R-t1 R-t3 scratch-call-codedesc-offset))
       (emit-store-argc-slot! R-t4 R-t1 R-t0 R-t2 argc)
       (emit-init-new-frame-hidden-dynamic! R-t4 R-t1 R-t0 R-t2 R-t3)
       (emit! (list 'la-pcrel R-t3 (runtime-scratch-chain)))
       (emit! (list 'ld R-t0 R-t3 scratch-call-codedesc-offset))
       (emit! (list 'ld R-t1 R-t3 scratch-call-seg-offset))
       (emit! (list 'ld R-t2 R-t0 abi-code-desc-frame-size-offset))
       (emit! (list 'ld R-t3 R-t0 abi-code-desc-entry-offset))
       (emit-set-new-seg-used-reg! R-t1 R-t2 R-t0)
       (emit! (list 'addi R-t2 R-t1 abi-segment-first-frame-offset))
       (emit-situate-segment! R-t1)
       (emit! (list 'addi R-sfp R-t2 0))
       (emit! (pcall-indirect R-t3 (label-chain-for ret-l))))))

  ;; Dedicated %call-with-prompt template: establish a fixed-layout prompt
  ;; barrier frame (slot0 = prompt object) between the wrapper frame and a
  ;; fresh callee frame, then call PROC with zero user args.  The callee's
  ;; return_gc_info is a prompt-boundary gc_info describing the barrier frame,
  ;; while the barrier's own return_gc_info describes the wrapper frame.
  (define (emit-call-with-prompt! inst)
    (define dst (sl-call-with-prompt-dst inst))
    (define proc (sl-call-with-prompt-proc inst))
    (define prompt (sl-call-with-prompt-prompt inst))
    (define site (sl-call-with-prompt-site inst))
    (define info (site-info site))
    (define site-l (sl-site-info-label info))
    (define save-map (sl-site-info-save-map info))
    (define barrier-size abi-prompt-barrier-frame-bytes)
    (define barrier-prompt-off abi-prompt-barrier-prompt-offset)
    (define barrier-info-l (scheme-prompt-barrier-info-label-name id site))
    (define ovf-l (fresh-label 'povf))
    (define cont-l (fresh-label 'povfc))
    (define proc-ret-l (fresh-label 'pproc-ret))
    (emit-save-regs! save-map)
    ;; t0=proc closure, t1=code-desc, t2=target frame size
    (operand->reg! proc R-t0)
    (emit! (list 'ld R-t1 R-t0 abi-closure-code-desc-offset))
    (emit! (list 'ld R-t2 R-t1 abi-code-desc-nparam-offset))
    (emit! (list 'li R-t3 abi-nparam-self))
    (emit! (branch-form 'bne R-t2 R-t3 trap-arity))
    (emit! (list 'ld R-t2 R-t1 abi-code-desc-frame-size-offset))
    ;; t3 = barrier frame base = sfp + wrapper frame size
    (emit! (frame-size-item id R-t3))
    (emit! (list 'add R-t3 R-sfp R-t3))
    ;; t4 = end = barrier base + barrier size + target frame size
    (emit! (list 'li R-t4 barrier-size))
    (emit! (list 'add R-t4 R-t3 R-t4))
    (emit! (list 'add R-t4 R-t4 R-t2))
    (emit! (branch-form 'bltu R-slim R-t4 ovf-l))
    ;; Normal path: initialize barrier frame B at t3.
    (emit! (list 'la-pcrel R-t4 (list site-l)))
    (emit! (list 'sd abi-scheme-frame-return-offset R-t3 R-t4))
    (emit! (list 'sub R-t4 R-sfp R-seg))
    (emit! (list 'sd abi-scheme-frame-parent-offset R-t3 R-t4))
    (emit! (list 'la-pcrel R-t4 (site-gc-info-label site)))
    (emit! (list 'sd abi-scheme-frame-return-gc-info-offset R-t3 R-t4))
    (operand->reg! prompt R-t4)
    (emit! (list 'sd barrier-prompt-off R-t3 R-t4))
    ;; Move t3 to the proc frame base P = B + barrier size.
    (emit! (list 'addi R-t3 R-t3 barrier-size))
    ;; P header: return into barrier return trampoline; parent is B.
    (emit! (list 'la-pcrel R-t4 (list proc-ret-l)))
    (emit! (list 'sd abi-scheme-frame-return-offset R-t3 R-t4))
    (emit! (list 'sub R-t4 R-t3 R-seg))
    (emit! (list 'addi R-t4 R-t4 (- barrier-size)))
    (emit! (list 'sd abi-scheme-frame-parent-offset R-t3 R-t4))
    (emit! (list 'la-pcrel R-t4 barrier-info-l))
    (emit! (list 'sd abi-scheme-frame-return-gc-info-offset R-t3 R-t4))
    ;; P.slot0 = proc closure (t0 still holds proc from above).
    (emit! (list 'sd (+ abi-scheme-frame-header-bytes 0) R-t3 R-t0))
    ;; Fresh hidden mark_map/frame_id for P (nparams = self only).  Keep
    ;; code-desc in t1; hidden init clobbers t0/t2/t4.
    (emit-init-new-frame-hidden-const! R-t3 R-t0 R-t2 R-t4 abi-nparam-self)
    (emit! (list 'ld R-t2 R-t1 abi-code-desc-frame-size-offset))
    (emit! (list 'ld R-t4 R-t1 abi-code-desc-entry-offset))
    ;; seg.used = max(used, P - seg + target_frame_size)
    (emit! (list 'sub R-t0 R-t3 R-seg))
    (emit! (list 'add R-t0 R-t0 R-t2))
    (emit-raise-seg-used! R-t0)
    (emit! (list 'addi R-sfp R-t3 0))
    (emit! (pcall-indirect R-t4 (label-chain-for proc-ret-l)))
    ;; Barrier return trampoline: proc returned with rv intact and sfp = B.
    ;; Its return_pc is SITE-L; record that as the indirect jump's CFG
    ;; continuation without emitting a dead physical jump.
    (emit! (list 'label proc-ret-l))
    (emit! (list 'ld R-t0 R-sfp abi-scheme-frame-return-offset))
    (emit! (list 'ld R-t1 R-sfp abi-scheme-frame-parent-offset))
    (emit! (branch-form 'beq R-t1 R-zero underflow-helper))
    (emit! (list 'add R-sfp R-seg R-t1))
    (emit! (pjump-indirect R-t0 (label-chain-for site-l)))
    (emit-site-label! site)
    (emit-restore-regs! save-map)
    (store-result! dst R-rv)
    (defer-stub!
     (lambda ()
       (emit! (list 'label ovf-l))
       (emit! (list 'la-pcrel R-t4 (list cont-l)))
       (emit! (pcall overflow-helper (label-chain-for cont-l)))
       (emit! (list 'label cont-l))
       ;; R-t1 = new segment base.  Barrier B is first frame at +64, proc
       ;; frame P follows B; segment underflow returns to site-l.
       (emit! (list 'la-pcrel R-t3 (runtime-scratch-chain)))
       (emit! (list 'sd scratch-prompt-seg-offset R-t3 R-t1))
       (emit! (list 'sub R-t0 R-sfp R-seg))
       (emit! (list 'la-pcrel R-t2 (list site-l)))
       (emit-init-segment-header! R-t1 R-seg R-t2 R-t0)
       ;; B header.
       (emit! (list 'addi R-t3 R-t1 abi-segment-first-frame-offset))
       (emit! (list 'la-pcrel R-t2 (list site-l)))
       (emit! (list 'sd abi-scheme-frame-return-offset R-t3 R-t2))
       (emit! (list 'sd abi-scheme-frame-parent-offset R-t3 R-zero))
       (emit! (list 'la-pcrel R-t2 (site-gc-info-label site)))
       (emit! (list 'sd abi-scheme-frame-return-gc-info-offset R-t3 R-t2))
       (operand->reg! prompt R-t2)
       (emit! (list 'sd barrier-prompt-off R-t3 R-t2))
       ;; P = B + barrier size.
       (emit! (list 'addi R-t3 R-t3 barrier-size))
       (emit! (list 'la-pcrel R-t2 (list proc-ret-l)))
       (emit! (list 'sd abi-scheme-frame-return-offset R-t3 R-t2))
       (emit! (list 'li R-t2 abi-segment-first-frame-offset))
       (emit! (list 'sd abi-scheme-frame-parent-offset R-t3 R-t2))
       (emit! (list 'la-pcrel R-t2 barrier-info-l))
       (emit! (list 'sd abi-scheme-frame-return-gc-info-offset R-t3 R-t2))
       (operand->reg! proc R-t0)
       (emit! (list 'sd (+ abi-scheme-frame-header-bytes 0) R-t3 R-t0))
       (emit! (list 'ld R-t1 R-t0 abi-closure-code-desc-offset))
       (emit-init-new-frame-hidden-const! R-t3 R-t0 R-t2 R-t4 abi-nparam-self)
       ;; Save P base across reloads in scratch-call-frame slot? use frame
       ;; scratch slot 96 after new seg saved.  We need target frame size and
       ;; entry from code-desc (t1 preserved).
       (emit! (list 'la-pcrel R-t0 (runtime-scratch-chain)))
       (emit! (list 'sd scratch-call-frame-offset R-t0 R-t3))
       (emit! (list 'ld R-t2 R-t1 abi-code-desc-frame-size-offset))
       (emit! (list 'ld R-t4 R-t1 abi-code-desc-entry-offset))
       (emit! (list 'la-pcrel R-t0 (runtime-scratch-chain)))
       (emit! (list 'sd scratch-call-codedesc-offset R-t0 R-t4))
       (emit! (list 'addi R-t2 R-t2 barrier-size))
       (emit! (list 'ld R-t1 R-t0 scratch-prompt-seg-offset))
       (emit-set-new-seg-used-reg! R-t1 R-t2 R-t0)
       (emit-situate-segment! R-t1)
       (emit! (list 'la-pcrel R-t0 (runtime-scratch-chain)))
       (emit! (list 'ld R-t3 R-t0 scratch-call-frame-offset))
       (emit! (list 'ld R-t4 R-t0 scratch-call-codedesc-offset))
       (emit! (list 'addi R-sfp R-t3 0))
       (emit! (pcall-indirect R-t4 (label-chain-for proc-ret-l))))))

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
    (define target-entry (car target))
    (define target-nparams (cadr target))
    (define target-flags (caddr target))
    (define target-min-nparams (cadddr target))
    (define variadic? (= target-flags abi-code-desc-arity-variadic))
    (define argc (vector-length args))
    (if variadic?
        (unless (and (>= argc target-min-nparams)
                     (<= argc (- target-nparams 2)))
          (error 'emit-scheme-program
                 "direct call ~a -> ~a arg count ~a out of variadic range"
                 id callee-id argc))
        (unless (= argc target-nparams)
          (error 'emit-scheme-program
                 "direct call ~a -> ~a arg count ~a != nparams ~a"
                 id callee-id argc target-nparams)))
    (define info (site-info site))
    (define ret-l (sl-site-info-label info))
    (define save-map (sl-site-info-save-map info))
    (define ovf-l (fresh-label 'dovf))
    (define cont-l (fresh-label 'dovfc))
    (emit-save-regs! save-map)
    (emit! (frame-size-item callee-id R-t3))
    (emit! (frame-size-item id R-t4))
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
    (when variadic?
      (emit! (list 'li R-t0 (scheme-make-fixnum (sub1 argc))))
      (emit! (list 'sd (+ abi-scheme-frame-header-bytes
                          (* 8 (- target-nparams 2)))
                   R-t4 R-t0)))
    (emit-init-new-frame-hidden-const! R-t4 R-t0 R-t1 R-t3 target-nparams)
    (emit! (list 'sub R-t0 R-t4 R-seg))
    (emit! (frame-size-item callee-id R-t3))
    (emit! (list 'add R-t0 R-t0 R-t3))
    (emit-raise-seg-used! R-t0)
    (emit! (list 'addi R-sfp R-t4 0))
    (emit! (pcall target-entry (label-chain-for ret-l)))
    (emit-site-label! site)
    (emit-restore-regs! save-map)
    (store-result! dst R-rv)
    (defer-stub!
     (lambda ()
       (emit! (list 'label ovf-l))
       (emit! (list 'la-pcrel R-t4 (list cont-l)))
       (emit! (pcall overflow-helper (label-chain-for cont-l)))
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
       (when variadic?
         (emit! (list 'li R-t0 (scheme-make-fixnum (sub1 argc))))
         (emit! (list 'sd (+ abi-scheme-frame-header-bytes
                             (* 8 (- target-nparams 2)))
                      R-t2 R-t0)))
       (emit-init-new-frame-hidden-const! R-t2 R-t0 R-t3 R-t4 target-nparams)
       (emit-set-new-seg-used-key! R-t1 callee-id)
       (emit-situate-segment! R-t1)
       (emit! (list 'addi R-sfp R-t2 0))
       (emit! (pcall target-entry (label-chain-for ret-l))))))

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
    ;; Save current frame's hidden mark_map/frame_id before staging/overflow.
    (emit! (list 'la-pcrel R-t0 (runtime-scratch-chain)))
    (emit! (list 'ld R-t1 R-sfp (hidden-mark-slot-offset nparams)))
    (emit! (list 'sd scratch-tail-mark-offset R-t0 R-t1))
    (emit! (list 'ld R-t1 R-sfp (hidden-id-slot-offset nparams)))
    (emit! (list 'sd scratch-tail-id-offset R-t0 R-t1))
    (define exact-l (fresh-label 'targexact))
    (define ok-l (fresh-label 'targok))
    (operand->reg! callee R-t0)
    (emit! (list 'ld R-t1 R-t0 abi-closure-code-desc-offset))
    (emit! (list 'ld R-t2 R-t1 abi-code-desc-nparam-offset))
    ;; keep target nparams for runtime hidden-slot placement and argc slot.
    (emit! (list 'la-pcrel R-t4 (runtime-scratch-chain)))
    (emit! (list 'sd scratch-tail-nparams-offset R-t4 R-t2))
    (emit! (list 'ld R-t3 R-t1 abi-code-desc-arity-flags-offset))
    (emit! (branch-form 'beq R-t3 R-zero exact-l))
    (emit! (list 'ld R-t4 R-t1 abi-code-desc-min-nparam-offset))
    (emit! (list 'li R-t3 (+ abi-nparam-self argc)))
    (emit! (branch-form 'bltu R-t3 R-t4 trap-arity))
    (emit! (list 'li R-t3 (+ 2 argc)))
    (emit! (branch-form 'bltu R-t2 R-t3 trap-arity))
    (emit! (jump-form ok-l))
    (emit! (list 'label exact-l))
    (emit! (list 'li R-t3 (+ abi-nparam-self argc)))
    (emit! (branch-form 'bne R-t2 R-t3 trap-arity))
    (emit! (list 'label ok-l))
    (emit! (list 'ld R-t2 R-t1 abi-code-desc-frame-size-offset))
    (emit! (frame-size-item id R-t4))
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
    ;; target frame now occupies sfp with size t2 (preserve entry in t3).
    (emit-store-argc-slot! R-sfp R-t1 R-t0 R-t4 argc)
    (emit-install-saved-tail-hidden-dynamic! R-sfp R-t0 R-t4)
    (emit! (list 'addi R-t0 R-t3 0))
    (emit! (list 'sub R-t3 R-sfp R-seg))
    (emit! (list 'add R-t3 R-t3 R-t2))
    (emit-raise-seg-used! R-t3)
    (emit! (pjump-indirect R-t0 #f))
    (defer-stub!
     (lambda ()
       (emit! (list 'label ovf-l))
       (emit! (list 'la-pcrel R-t4 (list cont-l)))
       (emit! (pcall overflow-helper (label-chain-for cont-l)))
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
       (emit! (jump-form write-l))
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
       (emit-store-argc-slot! R-t2 R-t0 R-t3 R-t4 argc)
       (emit-install-saved-tail-hidden-dynamic! R-t2 R-t3 R-t4)
       (emit! (list 'ld R-t4 R-t0 abi-code-desc-frame-size-offset))
       (emit! (list 'ld R-t3 R-t0 abi-code-desc-entry-offset))
       (emit-set-new-seg-used-reg! R-t1 R-t4 R-t0)
       (emit-situate-segment! R-t1)
       (emit! (list 'addi R-sfp R-t2 0))
       (emit! (pjump-indirect R-t3 #f)))))

  (define (emit-direct-tailcall! term)
    (define callee-id (sl-tailcall-direct-fn-id term))
    (define args (sl-tailcall-direct-args term))
    (define target (hash-ref fn-info callee-id
                             (lambda ()
                               (error 'emit-scheme-program
                                      "unknown direct tail callee ~a in ~a"
                                      callee-id id))))
    (define target-entry (car target))
    (define target-nparams (cadr target))
    (define target-flags (caddr target))
    (define target-min-nparams (cadddr target))
    (define variadic? (= target-flags abi-code-desc-arity-variadic))
    (define n (vector-length args))
    (if variadic?
        (unless (and (>= n target-min-nparams)
                     (<= n (- target-nparams 2)))
          (error 'emit-scheme-program
                 "direct tailcall ~a -> ~a arg count ~a out of variadic range"
                 id callee-id n))
        (unless (= n target-nparams)
          (error 'emit-scheme-program
                 "direct tailcall ~a -> ~a arg count ~a != nparams ~a"
                 id callee-id n target-nparams)))
    (define ovf-l (fresh-label 'tdovf))
    (define cont-l (fresh-label 'tdovfc))
    (define inherit-l (fresh-label 'tdtinherit))
    (define skip-free-l (fresh-label 'tdtnofree))
    (define write-l (fresh-label 'tdtwrite))
    ;; Save current frame's hidden mark_map/frame_id before staging/overflow.
    (emit! (list 'la-pcrel R-t0 (runtime-scratch-chain)))
    (emit! (list 'ld R-t1 R-sfp (hidden-mark-slot-offset nparams)))
    (emit! (list 'sd scratch-tail-mark-offset R-t0 R-t1))
    (emit! (list 'ld R-t1 R-sfp (hidden-id-slot-offset nparams)))
    (emit! (list 'sd scratch-tail-id-offset R-t0 R-t1))
    (define max-frame-l (fresh-label 'tdmax))
    (emit! (frame-size-item id R-t4))
    (emit! (frame-size-item callee-id R-t3))
    (emit! (branch-form 'bgeu R-t4 R-t3 max-frame-l))
    (emit! (list 'addi R-t4 R-t3 0))
    (emit! (list 'label max-frame-l))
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
    (when variadic?
      (emit! (list 'li R-t0 (scheme-make-fixnum (sub1 n))))
      (emit! (list 'sd (+ abi-scheme-frame-header-bytes
                          (* 8 (- target-nparams 2)))
                   R-sfp R-t0)))
    (emit-install-saved-tail-hidden! R-sfp R-t0 R-t1 target-nparams)
    (emit! (list 'sub R-t0 R-sfp R-seg))
    (emit! (frame-size-item callee-id R-t1))
    (emit! (list 'add R-t0 R-t0 R-t1))
    (emit-raise-seg-used! R-t0)
    (emit! (jump-form target-entry))
    (defer-stub!
     (lambda ()
       (emit! (list 'label ovf-l))
       (emit! (list 'la-pcrel R-t4 (list cont-l)))
       (emit! (pcall overflow-helper (label-chain-for cont-l)))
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
       (emit! (jump-form write-l))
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
       (when variadic?
         (emit! (list 'li R-t0 (scheme-make-fixnum (sub1 n))))
         (emit! (list 'sd (+ abi-scheme-frame-header-bytes
                             (* 8 (- target-nparams 2)))
                      R-t2 R-t0)))
       (emit-install-saved-tail-hidden! R-t2 R-t0 R-t3 target-nparams)
       (emit-set-new-seg-used-key! R-t1 callee-id)
       (emit-situate-segment! R-t1)
       (emit! (list 'addi R-sfp R-t2 0))
       (emit! (jump-form target-entry)))))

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
       ;; (caller_sfp, gc_info, caller_seg, ctx, resume_pc, scratch_addr,
       ;;  mode, tag_value, tag_slot_addr)
       (write-helper-reg! base (vector-ref cap-params 0) R-sfp)
       (write-helper-label! base (vector-ref cap-params 1)
                            (site-gc-info-label site))
       (write-helper-reg! base (vector-ref cap-params 2) R-seg)
       (write-helper-reg! base (vector-ref cap-params 3) R-ctx)
       (write-helper-label! base (vector-ref cap-params 4) site-l)
       (write-helper-label! base (vector-ref cap-params 5)
                            (runtime-scratch-chain))
       (write-helper-const! base (vector-ref cap-params 6) 0)
       (write-helper-const! base (vector-ref cap-params 7) 0)
       (write-helper-const! base (vector-ref cap-params 8) 0)))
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

  (define (emit-capture-delimited! inst)
    (define dst (sl-capture-delimited-dst inst))
    (define tag (sl-capture-delimited-tag inst))
    (define site (sl-capture-delimited-site inst))
    (define info (site-info site))
    (define site-l (sl-site-info-label info))
    (define save-map (sl-site-info-save-map info))
    (define normal-l (fresh-label 'dcapret))
    (define cap-helper (hash-ref helpers 'sc_stack_capture))
    (define cap-params (srt-helper-param-offsets cap-helper))
    (emit-save-regs! save-map)
    (emit-helper-call!
     cap-helper normal-l
     (lambda (base)
       (write-helper-reg! base (vector-ref cap-params 0) R-sfp)
       (write-helper-label! base (vector-ref cap-params 1)
                            (site-gc-info-label site))
       (write-helper-reg! base (vector-ref cap-params 2) R-seg)
       (write-helper-reg! base (vector-ref cap-params 3) R-ctx)
       (write-helper-label! base (vector-ref cap-params 4) site-l)
       (write-helper-label! base (vector-ref cap-params 5)
                            (runtime-scratch-chain))
       (write-helper-const! base (vector-ref cap-params 6) 1)
       (operand->reg! tag R-t0)
       (write-helper-reg! base (vector-ref cap-params 7) R-t0)
       (if (sl-imm? tag)
           (write-helper-const! base (vector-ref cap-params 8) 0)
           (begin
             (cond
               [(sl-vreg? tag)
                ;; Address of the pvreg's final slot home; L5 assigns the
                ;; offset and forces the pvreg to a slot.
                (emit! (phome-addr (fn-pv (sl-vreg-id tag)) R-t0))]
               [(sl-slot? tag)
                (emit! (list 'addi R-t0 R-sfp
                             (scheme-frame-slot-offset (sl-slot-index tag))))]
               [(sl-preg? tag)
                (error 'emit-scheme-program
                       "capture-delimited register tag ~a has no slot home"
                       (sl-preg-name tag))]
               [else
                (error 'emit-scheme-program
                       "capture-delimited tag operand has no frame slot: ~s" tag)])
             (write-helper-reg! base (vector-ref cap-params 8) R-t0)))))
    ;; A zero result means no matching prompt barrier frame.
    (emit! (branch-form 'beq R-rv R-zero trap-no-prompt))
    (emit! (list 'addi R-t0 R-rv 0))
    (emit! (list 'la-pcrel R-t1 (runtime-scratch-chain)))
    (emit! (list 'ld R-t2 R-t1 scratch-capture-total-offset))
    (emit! (list 'add R-ap R-t0 R-t2))
    (emit! (list 'ld R-lim R-ctx abi-ctx-from-end-offset))
    (emit-site-label! site)
    ;; Keep the tag value live at the safepoint so its slot is included in the
    ;; live_mask and updated by GC; the helper reloads it through tag_slot_addr.
    (when (sl-vreg? tag)
      (emit! (phome-load (fn-pv (sl-vreg-id tag)) R-t0)))
    (emit-restore-regs! save-map)
    (store-result! dst R-rv))

  ;; Dedicated non-returning abort-to-prompt transfer.  The runtime helper
  ;; walks active frames to the nearest matching prompt-barrier frame, truncates
  ;; frames above it and reclaims discarded arena segments.  It returns the
  ;; target segment/sfp/pc through raw scratch; this stub installs them and
  ;; jumps to the barrier's return site with the abort payload in rv.
  (define (emit-abort-to-prompt! args dst)
    (define tag (vector-ref args 0))
    (define value (vector-ref args 1))
    (define abort-helper (hash-ref helpers 'sc_stack_abort))
    (define abort-params (srt-helper-param-offsets abort-helper))
    (define ret-l (fresh-label 'abret))
    ;; Preserve delivered value in scratch across the runtime helper call.
    (operand->reg! value R-t0)
    (emit! (list 'la-pcrel R-t1 (runtime-scratch-chain)))
    (emit! (list 'sd scratch-abort-value-offset R-t1 R-t0))
    (emit-helper-call!
     abort-helper ret-l
     (lambda (base)
       ;; (caller_sfp, caller_seg, tag, out_addr, free_addr, arena_start)
       (write-helper-reg! base (vector-ref abort-params 0) R-sfp)
       (write-helper-reg! base (vector-ref abort-params 1) R-seg)
       (operand->reg! tag R-t0)
       (write-helper-reg! base (vector-ref abort-params 2) R-t0)
       (emit! (list 'la-pcrel R-t0 (runtime-scratch-chain)))
       (emit! (list 'addi R-t0 R-t0 scratch-abort-out-offset))
       (write-helper-reg! base (vector-ref abort-params 3) R-t0)
       (write-helper-label! base (vector-ref abort-params 4)
                            (segment-free-chain))
       (write-helper-const! base (vector-ref abort-params 5)
                            rv64-segment-arena-start)))
    (emit! (branch-form 'beq R-rv R-zero trap-no-prompt))
    ;; Helper return restored stale scheme stack registers from scratch; load
    ;; the truncated target instead without dereferencing discarded segments.
    (emit! (list 'la-pcrel R-t1 (runtime-scratch-chain)))
    (emit! (list 'ld R-t0 R-t1 scratch-abort-out-offset))
    (emit! (list 'ld R-t2 R-t1 scratch-abort-out-sfp-offset))
    (emit! (list 'ld R-t3 R-t1 scratch-abort-out-pc-offset))
    (emit! (list 'ld R-rv R-t1 scratch-abort-value-offset))
    (emit! (list 'ld R-t4 R-t0 abi-segment-limit-offset))
    (emit! (list 'add R-slim R-t0 R-t4))
    (emit! (list 'addi R-seg R-t0 0))
    (emit! (list 'addi R-sfp R-t2 0))
    (emit! (pjump-indirect R-t3 #f))
    ;; Unreachable result definition keeps the lowered primitive shape valid.
    (emit! (list 'li R-t0 abi-immediate-unspecified))
    (store-result! dst R-t0))

  ;; Delimited continuation apply/splice.  The runtime helper plans/truncates
  ;; the current stack and restores the unshared slice into fresh segments,
  ;; returning target stack/dynamic pointers in the apply scratch area.
  (define (emit-apply-continuation! args dst mode)
    (define cont (vector-ref args 0))
    (define value (vector-ref args 1))
    (define supplied-state? (= (vector-length args) 4))
    (define apply-helper (hash-ref helpers 'sc_stack_apply))
    (define apply-params (srt-helper-param-offsets apply-helper))
    (define ret-l (fresh-label 'apret))
    (operand->reg! cont R-t0)
    (emit-check-object-type! R-t0 'continuation)
    (operand->reg! value R-t0)
    (emit! (list 'la-pcrel R-t1 (runtime-scratch-chain)))
    (emit! (list 'sd scratch-resume-value-offset R-t1 R-t0))
    (when supplied-state?
      (operand->reg! (vector-ref args 2) R-t0)
      (emit! (list 'sd scratch-apply-state-prompt-offset R-t1 R-t0))
      (operand->reg! (vector-ref args 3) R-t0)
      (emit! (list 'sd scratch-apply-state-winders-offset R-t1 R-t0)))
    (emit-helper-call!
     apply-helper ret-l
     (lambda (base)
       ;; (caller_sfp, caller_fsize, caller_np, caller_seg, cont, mode,
       ;;  ctx, out_addr, cursor_addr, free_addr, seg_size, arena_start,
       ;;  arena_end)
       (write-helper-reg! base (vector-ref apply-params 0) R-sfp)
       (emit! (frame-size-item id R-t0))
       (write-helper-reg! base (vector-ref apply-params 1) R-t0)
       (write-helper-const! base (vector-ref apply-params 2) nparams)
       (write-helper-reg! base (vector-ref apply-params 3) R-seg)
       (operand->reg! cont R-t0)
       (write-helper-reg! base (vector-ref apply-params 4) R-t0)
       (write-helper-const! base (vector-ref apply-params 5) mode)
       (write-helper-reg! base (vector-ref apply-params 6) R-ctx)
       (emit! (list 'la-pcrel R-t0 (runtime-scratch-chain)))
       (emit! (list 'addi R-t0 R-t0 scratch-apply-base))
       (write-helper-reg! base (vector-ref apply-params 7) R-t0)
       (write-helper-label! base (vector-ref apply-params 8)
                            (segment-cursor-chain))
       (write-helper-label! base (vector-ref apply-params 9)
                            (segment-free-chain))
       (write-helper-const! base (vector-ref apply-params 10)
                            rv64-segment-size)
       (write-helper-const! base (vector-ref apply-params 11)
                            rv64-segment-arena-start)
       (write-helper-const! base (vector-ref apply-params 12)
                            rv64-segment-arena-end)))
    (emit! (branch-form 'beq R-rv R-zero trap-no-prompt))
    (emit! (list 'la-pcrel R-t1 (runtime-scratch-chain)))
    ;; Restore target dynamic roots before switching stack.  The 4-arg
    ;; primitives provide pre-spliced chains; the 2-arg forms use the helper's
    ;; basic barrier/outer fallback.
    (if supplied-state?
        (begin
          (emit! (list 'ld R-t0 R-t1 scratch-apply-state-prompt-offset))
          (emit! (list 'sd abi-ctx-current-prompt-offset R-ctx R-t0))
          (emit! (list 'ld R-t0 R-t1 scratch-apply-state-winders-offset))
          (emit! (list 'sd abi-ctx-current-winders-offset R-ctx R-t0)))
        (begin
          (emit! (list 'ld R-t0 R-t1 scratch-apply-target-prompt-offset))
          (emit! (list 'sd abi-ctx-current-prompt-offset R-ctx R-t0))
          (emit! (list 'ld R-t0 R-t1 scratch-apply-target-winders-offset))
          (emit! (list 'sd abi-ctx-current-winders-offset R-ctx R-t0))))
    (emit! (list 'ld R-t0 R-t1 scratch-apply-target-seg-offset))
    (emit! (list 'ld R-t2 R-t1 scratch-apply-target-sfp-offset))
    (emit! (list 'ld R-t3 R-t1 scratch-apply-target-pc-offset))
    (emit! (list 'ld R-rv R-t1 scratch-resume-value-offset))
    (emit! (list 'ld R-t4 R-t0 abi-segment-limit-offset))
    (emit! (list 'add R-slim R-t0 R-t4))
    (emit! (list 'addi R-seg R-t0 0))
    (emit! (list 'addi R-sfp R-t2 0))
    (emit! (pjump-indirect R-t3 #f))
    (emit! (list 'li R-t0 abi-immediate-unspecified))
    (store-result! dst R-t0))

  (define (emit-resume! inst)
    (define cont (sl-resume-cont inst))
    (define value (sl-resume-value inst))
    (define restore-helper (hash-ref helpers 'sc_stack_restore))
    (define restore-params (srt-helper-param-offsets restore-helper))
    (define ret-l (fresh-label 'resret))
    ;; Keep cont/value in raw scratch globals across the helper call.  Validate
    ;; the continuation object before dereferencing its snapshot fields.
    (operand->reg! cont R-t0)
    (emit-check-object-type! R-t0 'continuation)
    (emit! (list 'la-pcrel R-t1 (runtime-scratch-chain)))
    (emit! (list 'sd scratch-resume-cont-offset R-t1 R-t0))
    (operand->reg! value R-t0)
    (emit! (list 'sd scratch-resume-value-offset R-t1 R-t0))
    (emit-helper-call!
     restore-helper ret-l
     (lambda (base)
       ;; (cont, old_seg, cursor_addr, free_addr, seg_size,
       ;;  arena_start, arena_end, boot_base)
       (emit! (list 'la-pcrel R-t3 (runtime-scratch-chain)))
       (emit! (list 'ld R-t0 R-t3 scratch-resume-cont-offset))
       (emit! (list 'sd (vector-ref restore-params 0) base R-t0))
       (write-helper-reg! base (vector-ref restore-params 1) R-seg)
       (write-helper-label! base (vector-ref restore-params 2)
                            (segment-cursor-chain))
       (write-helper-label! base (vector-ref restore-params 3)
                            (segment-free-chain))
       (write-helper-const! base (vector-ref restore-params 4) rv64-segment-size)
       (write-helper-const! base (vector-ref restore-params 5)
                            rv64-segment-arena-start)
       (write-helper-const! base (vector-ref restore-params 6)
                            rv64-segment-arena-end)
       (write-helper-const! base (vector-ref restore-params 7)
                            rv64-boot-stack-address)))
    ;; The restore helper runs on the dedicated runtime stack and reclaims the
    ;; old active arena chain before allocating recovered segments (bottom
    ;; snapshot is restored into the static boot segment), so resume never
    ;; holds old + new stacks in the arena at the same time.  A zero result
    ;; means the continuation has no top_snapshot and is corrupt.
    (emit! (branch-form 'beq R-rv R-zero trap-heap-corrupt))
    ;;
    ;; R-rv holds the new top segment base.  Install the fresh stack and jump
    ;; to continuation.resume_pc with rv = delivered value.  The helper return
    ;; path restored stale scheme stack registers from scratch; they are
    ;; overwritten below without dereferencing the reclaimed old stack.
    (emit! (list 'la-pcrel R-t1 (runtime-scratch-chain)))
    (emit! (list 'ld R-t2 R-t1 scratch-resume-cont-offset))
    ;; Restore continuation dynamic state (prompt chain + winder chain).
    (emit! (list 'ld R-t3 R-t2 abi-continuation-prompt-chain-offset))
    (emit! (list 'sd abi-ctx-current-prompt-offset R-ctx R-t3))
    (emit! (list 'ld R-t3 R-t2 abi-continuation-winders-offset))
    (emit! (list 'sd abi-ctx-current-winders-offset R-ctx R-t3))
    (emit! (list 'ld R-t3 R-t1 scratch-resume-value-offset))
    (emit! (list 'ld R-t4 R-t2 abi-continuation-resume-pc-offset))
    (emit! (list 'ld R-t2 R-t2 abi-continuation-top-sfp-offset))
    (emit! (list 'add R-sfp R-rv R-t2))
    (emit! (list 'ld R-t1 R-rv abi-segment-limit-offset))
    (emit! (list 'add R-slim R-rv R-t1))
    (emit! (list 'addi R-seg R-rv 0))
    (emit! (list 'addi R-rv R-t3 0))
    (emit! (pjump-indirect R-t4 #f)))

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
      [(sl-alloc-dyn? inst)
       (emit-alloc-dyn! inst)]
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
       (define type-name (if (pair? type) (car type) type))
       (define flags (if (pair? type) (cdr type) 0))
       (define code (if (symbol? type-name) (abi-type-code type-name) type-name))
       (emit-allocation! (sl-obj-alloc-site inst)
                         size
                         (abi-make-object-header size code 0 flags)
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
       (unless (memq (sl-store-type inst) '(value raw))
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
      [(sl-call-with-prompt? inst) (emit-call-with-prompt! inst)]
      [(sl-capture? inst) (emit-capture! inst)]
      [(sl-capture-delimited? inst) (emit-capture-delimited! inst)]
      [(sl-resume? inst) (emit-resume! inst)]
      [(sl-marks-bundle? inst)
       (emit-current-marks-bundle! (sl-marks-bundle-tag inst)
                                   (sl-marks-bundle-dst inst)
                                   (sl-marks-bundle-site inst))]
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
       (emit! (pjump-indirect R-t0 #f))]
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
    [(prompt) abi-gc-info-site-kind-call-return]
    [(prompt-boundary) abi-gc-info-site-kind-prompt-boundary]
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

(define (scheme-function-metadata fn plan frame-size slot-count slot-classes
                                  [site-live-slots #f])
  (define id (sl-function-id fn))
  (define nparams (sl-function-nparams fn))
  (define site-map (scheme-pre-frame-plan-site-map plan))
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
      (define final-live-slots
        (if site-live-slots
            (sort (remove-duplicates
                   (cons (+ nparams abi-frame-mark-slot-delta)
                         (hash-ref site-live-slots site '())))
                  <)
            (sl-site-info-live-slots info)))
      (define mask-words
        (scheme-live-mask-words final-live-slots
                                slot-count slot-classes))
      (define site-kind
        (site-kind-code-int (sl-site-info-kind info)))
      (define prompt-site? (eq? (sl-site-info-kind info) 'prompt))
      (define barrier-mask-label
        (scheme-prompt-barrier-mask-label-name id site))
      (define barrier-info-label
        (scheme-prompt-barrier-info-label-name id site))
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
         (list 'b64 nparams)          ; +32 aux_slot_base = nparams
         (list 'b64 0)))              ; +40 reserved
      (define barrier-items
        (if prompt-site?
            (list
             (list (list 'align 8)
                   (cons 'label barrier-mask-label)
                   (list 'b64 1))
             (list
              (list 'align 8)
              (cons 'label barrier-info-label)
              (list 'b64 barrier-mask-label) ; +0 live_mask_ptr (slot0 only)
              (list 'b64 1)                  ; +8 slot_count
              (list 'b64 abi-gc-info-site-kind-prompt-boundary) ; +16
              (list 'b64 (list (sl-site-info-label info))) ; +24 resume_pc
              (list 'b64 0)                  ; +32 aux_slot_base (no hidden slots)
              (list 'b64 0)))                ; +40 reserved
            '()))
      (define extra-labels
        (if prompt-site?
            (list barrier-mask-label barrier-info-label)
            '()))
      (list (append mask-items gc-info-items
                    (append* barrier-items))
            (append (list gc-info-label live-mask-label) extra-labels))))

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
     (list 'b64 (sl-function-arity-flags fn))  ; +32 arity flags
     (list 'b64 (sl-function-min-nparams fn))  ; +40 min nparam (incl self)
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

(define (emit-scheme-prelayout-program program plans)
  (unless (sl-program? program)
    (error 'emit-scheme-program
           "expected sl-program, got ~s" program))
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

  (define functions (sl-program-functions program))
  (define fn-info
    (for/hash ([fn (in-vector functions)])
      (define fid (sl-function-id fn))
      (hash-ref plans fid
                (lambda ()
                  (error 'emit-scheme-program
                         "missing pre-frame plan for ~a" fid)))
      (values fid
              (list (sl-entry-label fid)
                    (sl-function-nparams fn)
                    (sl-function-arity-flags fn)
                    (sl-function-min-nparams fn)))))
  ;; Runtime helper metadata from the srt bundle.
  (define srt-bundle (load-srt-bundle))
  (define helpers (srt-bundle-helpers srt-bundle))
  ;; Runtime/GC helpers execute on the dedicated runtime stack, so their
  ;; static call-chain budget must fit in that stack from the fixed helper
  ;; frame base.  This makes srt helper overflow checks unreachable.
  (define max-runtime-helper-stack
    (- rv64-runtime-stack-size rv64-runtime-helper-frame-offset))
  (for ([(name helper) (in-hash helpers)])
    (define budget (srt-helper-budget helper))
    (when (> budget max-runtime-helper-stack)
      (error 'emit-scheme-program
             "runtime helper ~a stack budget ~a exceeds runtime stack capacity ~a"
             name budget max-runtime-helper-stack)))

  (define emitted-fns
    (for/list ([fn (in-vector functions)])
      (define plan (hash-ref plans (sl-function-id fn)))
      (define raw-items (emit-function fn plan fn-info helpers))
      (list fn plan raw-items)))
  (define body-items (append* (map caddr emitted-fns)))
  (define function-units
    (for/list ([entry (in-list emitted-fns)])
      (define fn (car entry))
      (define plan (cadr entry))
      (define raw (caddr entry))
      (define code (raw-items->unit-code raw))
      (scheme-emit-unit 'function (sl-function-id fn)
                        code (scheme-pre-frame-plan-frame-plan plan))))

  (define metadata-functions
    (for/list ([entry (in-list emitted-fns)])
      (cons (car entry) (cadr entry))))
  ;; Function metadata depends on final post-RA frame/slot counts; pre-emit
  ;; leaves only the type descriptor table here and pre-compile appends the
  ;; per-function metadata after allocation.
  (define rodata-items (scheme-type-desc->rich-data))
  (define rodata-labels (scheme-type-desc-labels))

  ;; Global/constant/extra root tables in data segment (design/scheme-gc.md §1.3).
  (define globals (sl-program-globals program))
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
  (define frame-counter-chain* (frame-counter-chain))
  (define context-chain (list 'sc_context))
  (define bss-items
    (list (list 'align 8)
          (cons 'label cursor-chain)
          (list 'reserve 8)
          (cons 'label free-chain)
          (list 'reserve 8)
          (cons 'label scratch-chain)
          (list 'reserve runtime-scratch-bytes)
          (cons 'label frame-counter-chain*)
          (list 'reserve 8)
          (cons 'label context-chain)
          (list 'reserve abi-scheme-context-bytes)))
  (define bss-labels
    (list cursor-chain free-chain scratch-chain frame-counter-chain* context-chain))

  (define start-fn (sl-program-start-fn program))
  (define start-entry
    (for/first ([entry (in-list emitted-fns)]
                #:when (eq? (sl-function-id (car entry)) start-fn))
      entry))
  (define start-nparams
    (and start-entry (sl-function-nparams (car start-entry))))
  (define boot-mark-off
    (+ rv64-scheme-boot-initial-sfp-offset
       abi-scheme-frame-header-bytes
       (* 8 (+ start-nparams abi-frame-mark-slot-delta))))
  (define boot-id-off
    (+ rv64-scheme-boot-initial-sfp-offset
       abi-scheme-frame-header-bytes
       (* 8 (+ start-nparams abi-frame-frame-id-slot-delta))))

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
      ,(pframesize start-fn R-t1)
      (addi ,R-t1 ,R-t1 ,rv64-scheme-boot-initial-sfp-offset)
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
      ;; start frame hidden aux slots: empty mark_map, first frame_id is
      ;; interned symbol id 1, next counter value is symbol id 2.
      (li ,R-t1 ,abi-immediate-null)
      (sd ,boot-mark-off ,R-t0 ,R-t1)
      (li ,R-t1 ,(scheme-make-symbol-id 1))
      (sd ,boot-id-off ,R-t0 ,R-t1)
      (li ,R-t2 ,(scheme-make-symbol-id 2))
      (la-pcrel ,R-t3 ,(frame-counter-chain))
      (sd 0 ,R-t3 ,R-t2)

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

      ;; context value roots start as undefined immediate; prompt chain = null
      (li ,R-t0 ,abi-immediate-undefined)
      (sd ,abi-ctx-symbol-table-offset ,R-ctx ,R-t0)
      (sd ,abi-ctx-current-exception-offset ,R-ctx ,R-t0)
      (sd ,abi-ctx-current-parameters-offset ,R-ctx ,R-t0)
      (li ,R-t0 ,abi-immediate-null)
      (sd ,abi-ctx-current-prompt-offset ,R-ctx ,R-t0)
      (sd ,abi-ctx-current-winders-offset ,R-ctx ,R-t0)
      (sd ,abi-ctx-reserved-root-offset ,R-ctx ,R-t0)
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
      ,(jump-form halt-label)
      (label ,trap-no-prompt)
      (li ,R-rv ,abi-exit-no-prompt)
      ,(jump-form halt-label)
      (label ,trap-result-arity)
      (li ,R-rv ,abi-exit-result-arity)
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

  (define underflow-bottom-l 'sc_stack_underflow_bottom)
  (define underflow-items
    `((label ,underflow-helper)
      (ld ,R-t0 ,R-seg ,abi-segment-link-offset)
      (ld ,R-t2 ,R-seg ,abi-segment-ur-ret-addr-offset)
      (ld ,R-t3 ,R-seg ,abi-segment-ur-parent-sfp-offset)
      ;; Underflow past the static boot segment is a fatal stack error; never
      ;; push the non-arena boot segment onto the arena free list.
      (li ,R-t1 ,rv64-segment-arena-start)
      ,(branch-form 'bltu R-seg R-t1 underflow-bottom-l)
      ;; Retire the old arena segment into the free list.
      (la-pcrel ,R-t1 (sc_runtime segment_free))
      (ld ,R-t4 ,R-t1 0)
      (sd ,abi-segment-free-next-offset ,R-seg ,R-t4)
      (sd 0 ,R-t1 ,R-seg)
      (addi ,R-seg ,R-t0 0)
      (ld ,R-t4 ,R-seg ,abi-segment-limit-offset)
      (add ,R-slim ,R-seg ,R-t4)
      (add ,R-sfp ,R-t0 ,R-t3)
      (jalr ,R-zero ,R-t2 0)
      (label ,underflow-bottom-l)
      (li ,R-rv 6)
      ,(jump-form halt-label)))

  (define boot-unit
    (scheme-emit-unit 'platform 'sc-platform-boot
                      (raw-items->unit-code boot-items) #f))
  (define tail-items
    (append finish-items halt-items trap-items overflow-items underflow-items))
  (define tail-unit
    (scheme-emit-unit 'platform 'sc-platform-tail
                      (raw-items->unit-code tail-items) #f))
  (define units
    (append (list boot-unit) function-units (list tail-unit)))
  (define code
    (pcode
     (append* (for/list ([u (in-list units)])
                (pcode-blocks (scheme-emit-unit-code u))))
     '()))
  (define defined-labels
    (append* (for/list ([u (in-list units)])
               (scheme-pcode-defined-labels (scheme-emit-unit-code u)))))
  ;; Scheme emission does not produce source-map anchors yet.
  (scheme-prelayout-program units code metadata-functions rodata-items defined-labels
                            rodata-labels data-rich-data data-labels
                            bss-items bss-labels #()))
