#lang racket/base

;; Compiler-managed scheme -> rt boundary emitter.
;;
;; Shape:
;;   (boundary-call dst (c <rt-entry>) sig flags state-param state arg ... ret)
;;
;; `state-param` is `(i #f)` or `(i <rt-param-index>)` from the L2 manifest.
;; The per-call boundary-state slot lives in the scheme caller frame and moves
;; with the active stack block.  Its current address is recorded in the
;; per-process world-context field `wc-boundary-state` (reachable through the
;; fixed ctx register), so scheme return recovery and rt may-gc? helpers both
;; observe the GC-relocated address.
;;
;; When state-param is an integer, the explicit rt parameter slot receives the
;; stable per-process `ctx` pointer, not the moving boundary-state address.
;; rt helpers read/reload `ctx.wc-boundary-state`; GC updates that field when it
;; flips the scheme stack.
;;
;; Separation contract (see design/separation-model.md):
;;   - the rt callee root frame base comes from world-context `wc-rt-sfp`
;;     (no direct reference to rt's local `rt-stack` data label);
;;   - rt callee frames use the rt raw 24-byte frame header; rt world roles are
;;     loaded from world-context and restored to it after return;
;;   - scheme caller roles are saved/restored through the per-call raw
;;     boundary-state slot;
;;   - boundary calls are non-reentrant per scheme world; state is per-process
;;     rather than image-global, so multiple processes can each own a context.

(provide emit-boundary-call
         emit-boundary-call-sequence)

(require racket/list
         "../../../rt/compiler/core/emit/memory.rkt"
         "../../../rt/compiler/core/ir.rkt"
         "../../../rt/compiler/core/asm.rkt"
         "../../../rt/compiler/core/frame.rkt"
         "../../../rt/compiler/core/registers.rkt"
         "../../../rt/compiler/core/types.rkt"
         "../../../rt/compiler/core/link-contract.rkt"
         "layout.rkt"
         "gc-abi.rkt"
         "meta.rkt"
         "runtime-helpers.rkt")

(define (raw-width-store w)
  (case w
    [(1) 'sb] [(2) 'sh] [(4) 'sw] [(8) 'sd]
    [else (errorf 'emit "bad boundary raw width ~a" w)]))

(define (store-at base off reg width)
  (define m (raw-width-store width))
  (if (fits12? off)
      (list (asm-insn m reg base off))
      (list (asm-insn 'li 'x31 off)
            (asm-insn 'add 'x31 base 'x31)
            (asm-insn m reg 'x31 0))))

(define (layout-params-normalized layout)
  (for/list ([p (in-list (frame-layout-params layout))])
    (list (cadr p) (caddr p) (cadddr p))))

(define (l1-export-for-label boundary-abi label)
  (define chain (link-label->chain label))
  (findf (lambda (e)
           (and (export? e)
                (eq? (export-kind e) 'code)
                (equal? (link-label->chain (export-symbol e)) chain)))
         boundary-abi))

(define (external-params-normalized export)
  (for/list ([p (in-list (code-abi-params (export-abi export)))])
    (list (code-abi-param-offset p)
          (code-abi-param-kind p)
          (code-abi-param-width p))))

(define (intrinsic-boundary-export target-label)
  (equal? (link-label->chain target-label)
          (link-label->chain gc-boundary-label)))

;; State runtime helpers have frozen raw-8 parameter shapes identical to their
;; manifest rows.  Actual driver builds always provide the real rt L1 exports
;; first; this fallback keeps standalone scheme backend emission tests able to
;; resolve those calls without compiling the runtime world.
(define (intrinsic-state-export target-label)
  (define e (state-runtime-helper-find target-label))
  (and e
       (let* ([field (lambda (key)
                       (define p (assq key (cdr e)))
                       (and p (cadr p)))]
              [args (field 'args)]
              [state-param (field 'state-param)]
              [n (+ (length args) (if state-param 1 0))])
         (list 512
               (for/list ([i (in-range n)])
                 (list (+ 24 (* i 8)) 'raw 8))))))

(define (resolve-callee target-label code-info boundary-abi)
  (define export (l1-export-for-label boundary-abi target-label))
  (define info (hash-ref code-info target-label #f))
  (cond
    [export
     (define frame-size (code-abi-frame-size (export-abi export)))
     (define eparams (external-params-normalized export))
     (when info
       (define layout (cdr info))
       (unless (and (= frame-size (frame-layout-size layout))
                    (equal? eparams (layout-params-normalized layout)))
         (errorf 'emit
                 "boundary-call ~a L1 export disagrees with module layout"
                 target-label)))
     (values frame-size eparams)]
    [info
     (when (core-fun-scheme? (car info))
       (errorf 'emit "boundary-call target ~a is not an rt function"
               target-label))
     (define layout (cdr info))
     (values (frame-layout-size layout)
             (layout-params-normalized layout))]
    [(intrinsic-boundary-export target-label)
     ;; Scheme-state GC slow path: explicit raw state parameter from gc-abi.
     ;; When the runtime world export is supplied via boundary-abi, the export
     ;; branch above validates/takes precedence instead of this frozen shape.
     (values gc-boundary-frame-size
             (list (list gc-boundary-param-offset 'raw 8)))]
    [(intrinsic-state-export target-label)
     => (lambda (x) (values (car x) (cadr x)))]
    [else
     (errorf 'emit
             "boundary-call to unknown rt entry ~a (no export or module layout)"
             target-label)]))

(define (emit-boundary-call-sequence* fun layout code-info boundary-abi
                                      target-label state-slot-id live-map-label
                                      ret-address rands flags state-index)
  (define state-off (slot-off! layout state-slot-id))
  (define-values (rt-frame-size params)
    (resolve-callee target-label code-info boundary-abi))
  (define index state-index)
  (cond
    [(not index)
     (unless (= (length params) (length rands))
       (errorf 'emit "boundary-call ~a expects ~a user args, rt has ~a"
               target-label (length rands) (length params)))]
    [else
     (unless (and (exact-nonnegative-integer? index)
                  (< index (length params)))
       (errorf 'emit "boundary-call ~a state-param ~a out of range"
               target-label index))
     (unless (= (length params) (add1 (length rands)))
       (errorf 'emit "boundary-call ~a expects ~a user args + state param"
               target-label (length rands)))
     (define sp (list-ref params index))
     (unless (and (eq? (cadr sp) 'raw) (= (caddr sp) 8))
       (errorf 'emit "boundary-call ~a state param must be raw 8, got ~a"
               target-label sp))])
  (define user-params
    (if (not index)
        params
        (for/list ([p (in-list params)] [i (in-naturals)]
                   #:unless (= i index))
          p)))
  (define leaf? (and (memq 'leaf flags) #t))
  (define arg-copy
    (append*
     (for/list ([rand (in-list rands)]
                [param (in-list user-params)])
       (define off (car param))
       (define kind (cadr param))
       (define width (caddr param))
       (unless (eq? kind 'raw)
         (errorf 'emit "boundary-call ~a cannot pass ~a param yet"
                 target-label kind))
       (define-values (pre r) (operand->reg layout 'val rand 'x29))
       (append pre (store-at 'x30 off r width)))))
  (define frame-build
    (append
     (list
      ;; rt world root frame base is shared through world-context; never
      ;; reference rt's local rt-stack symbol from the scheme world.
      (asm-insn 'ld 'x30 abi-ctx (world-context-offset 'wc-rt-sfp))
      (asm-insn 'la 'x31 (asm-sym ret-address))
      (asm-insn 'sd 'x31 'x30 0)
      (asm-insn 'sd 'x0 'x30 8)
      (asm-insn 'sd 'x0 'x30 16))
     arg-copy))
  (define state-fill
    (append
     (address+ 'x29 abi-sfp state-off)
     (if leaf?
         '()
         (list
          (asm-insn 'la 'x31 (asm-sym live-map-label))
          (asm-insn 'sd 'x31 'x29 (boundary-state-offset 'bs-live-map))))
     (list
      (asm-insn 'sd abi-ctx 'x29 (boundary-state-offset 'bs-ctx))
      (asm-insn 'sd abi-seg 'x29 (boundary-state-offset 'bs-scheme-seg))
      (asm-insn 'sd abi-slim 'x29 (boundary-state-offset 'bs-scheme-slim))
      (asm-insn 'sd abi-sfp 'x29 (boundary-state-offset 'bs-scheme-sfp))
      (asm-insn 'sd abi-seg-lim 'x29 (boundary-state-offset 'bs-scheme-heap-lim))
      (asm-insn 'sd abi-seg-ap 'x29 (boundary-state-offset 'bs-scheme-heap-ap))
      (asm-insn 'sd 'x0 'x29 (boundary-state-offset 'bs-reserved))
      ;; Publish the active boundary-state slot in the per-process context.
      ;; GC relocates this field when it moves the active scheme stack block.
      (asm-insn 'sd 'x29 abi-ctx (world-context-offset 'wc-boundary-state))
      ;; Publish the current scheme fixed roles into the stable per-process
      ;; context mirror.  GC stack/heap moves update these fields too; the
      ;; return path reloads from them so a state helper that rewrites the
      ;; active stack slice cannot invalidate the caller recovery state.
      (asm-insn 'sd abi-seg abi-ctx (world-context-offset 'wc-scheme-seg))
      (asm-insn 'sd abi-slim abi-ctx (world-context-offset 'wc-scheme-slim))
      (asm-insn 'sd abi-sfp abi-ctx (world-context-offset 'wc-scheme-sfp))
      (asm-insn 'sd abi-seg-lim abi-ctx (world-context-offset 'wc-scheme-heap-lim))
      (asm-insn 'sd abi-seg-ap abi-ctx (world-context-offset 'wc-scheme-heap-ap)))
     (if (not index)
         '()
         ;; Explicit state-param passes the stable per-process ctx handle.
         (store-at 'x30 (car (list-ref params index)) abi-ctx 8))))
  (define world-switch
    (append
     (list
      (asm-insn 'ld 'x31 'x29 (boundary-state-offset 'bs-ctx))
      (asm-insn 'ld abi-seg 'x31 (world-context-offset 'wc-rt-seg))
      (asm-insn 'ld abi-slim 'x31 (world-context-offset 'wc-rt-slim))
      (asm-insn 'ld abi-seg-lim 'x31 (world-context-offset 'wc-rt-arena-lim))
      (asm-insn 'ld abi-seg-ap 'x31 (world-context-offset 'wc-rt-arena-ap))
      ;; The rt callee root frame was built at world-context wc-rt-sfp (x30).
      (asm-insn 'addi abi-sfp 'x30 0)
      (asm-insn 'li 'x29 rt-frame-size)
      (asm-insn 'add 'x29 abi-sfp 'x29)
      (asm-insn 'bltu abi-slim 'x29 (asm-sym scheme-stack-fault-label))
      (asm-insn 'j (asm-sym target-label)))))
  (define restore-world
    (list
     ;; Save rt fixed roles into the per-process context.
     (asm-insn 'sd abi-seg abi-ctx (world-context-offset 'wc-rt-seg))
     (asm-insn 'sd abi-slim abi-ctx (world-context-offset 'wc-rt-slim))
     (asm-insn 'sd abi-sfp abi-ctx (world-context-offset 'wc-rt-sfp))
     (asm-insn 'sd abi-seg-lim abi-ctx (world-context-offset 'wc-rt-arena-lim))
     (asm-insn 'sd abi-seg-ap abi-ctx (world-context-offset 'wc-rt-arena-ap))
     ;; Restore scheme fixed roles from the stable per-process context mirror.
     ;; The boundary-state slot still owns the per-call live-map/raw snapshot
     ;; for GC relocation; the ctx mirror stays valid even when a state helper
     ;; restores/overwrites the active stack slice.
     (asm-insn 'ld abi-seg abi-ctx (world-context-offset 'wc-scheme-seg))
     (asm-insn 'ld abi-slim abi-ctx (world-context-offset 'wc-scheme-slim))
     (asm-insn 'ld abi-sfp abi-ctx (world-context-offset 'wc-scheme-sfp))
     (asm-insn 'ld abi-seg-lim abi-ctx (world-context-offset 'wc-scheme-heap-lim))
     (asm-insn 'ld abi-seg-ap abi-ctx (world-context-offset 'wc-scheme-heap-ap))))
  (append
   frame-build
   state-fill
   world-switch
   (list (asm-label ret-address))
   restore-world))

(define (emit-boundary-call-sequence fun layout code-info boundary-abi
                                     target-label state-slot-id live-map-label
                                     ret-address rands flags state-index)
  ;; All callers (including internal GC slow paths) must pass an explicit
  ;; state-param index or #f; there is no hidden-last convention.
  (emit-boundary-call-sequence*
   fun layout code-info boundary-abi target-label state-slot-id
   live-map-label ret-address rands flags state-index))

(define (flags-valid? flags)
  (or (equal? flags '(leaf)) (equal? flags '(may-gc?))))

(define (sig-valid? sig)
  (and (list? sig)
       (andmap (lambda (x)
                 (and (pair? x) (eq? (car x) 'raw)
                      (= 2 (length x))
                      (memv (cadr x) '(1 2 4 8))))
               sig)))

(define (emit-boundary-call fun layout globals code-info instr boundary-abi)
  (define args (core-instr-args instr))
  (define dst (car args))
  (define target-op (cadr args))
  (define sig (caddr args))
  (define flags (cadddr args))
  (define state-param-op (list-ref args 4))
  (define state-op (list-ref args 5))
  (define payload (list-tail args 6)) ; (arg ... ret-label)
  (define ret-label (last args))
  (define rands (drop-right payload 1))
  (unless (core-operand-code? target-op)
    (errorf 'emit "boundary-call target must be a code operand: ~a" target-op))
  (unless (flags-valid? flags)
    (errorf 'emit "boundary-call flags must be (leaf) or (may-gc?): ~a" flags))
  (unless (core-operand-slot? state-op)
    (errorf 'emit "boundary-call state operand must be a frame slot: ~a" state-op))
  (unless (core-operand-imm? state-param-op)
    (errorf 'emit "boundary-call state-param must be an imm operand: ~a"
            state-param-op))
  (define state-slot-id (core-operand-slot-id state-op))
  (define state-index (core-operand-imm-value state-param-op))
  (define target-label (core-operand-code-label target-op))
  (unless (= (length sig) (length rands))
    (errorf 'emit "boundary-call ~a signature/argument count mismatch"
            target-label))
  (unless (sig-valid? sig)
    (errorf 'emit "boundary-call ~a sig must be raw scalar shapes: ~a"
            target-label sig))
  (define ret-address (qualify fun ret-label))
  (define live-map-label (scheme-live-map-label (core-fun-label fun) ret-label))
  (define sequence
    (emit-boundary-call-sequence*
     fun layout code-info boundary-abi target-label state-slot-id
     live-map-label ret-address rands flags state-index))
  (define ret-store
    (cond
      [(not dst) '()]
      [(core-operand-preg? dst)
       (define d (core-operand-preg-name dst))
       (if (eq? d abi-rv) '() (list (asm-insn 'addi d abi-rv 0)))]
      [(core-operand-slot? dst)
       (define id (core-operand-slot-id dst))
       (define t (slot-type! fun id))
       (emit-store* layout t (core-s id) (core-i 0) (core-p abi-rv))]
      [else (errorf 'emit "bad boundary-call dst: ~a" dst)]))
  (append sequence ret-store))
