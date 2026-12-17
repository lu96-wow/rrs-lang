#lang racket/base

;; Compiler-managed scheme -> rt boundary emitter.
;;
;; Shape:
;;   (boundary-call dst (c <rt-entry-label>) sig flags state arg ... ret-label)
;;
;; `state` is a raw 64-byte frame slot in the scheme caller frame (allocated
;; per call site by scheme lowering).  Its layout is frozen in boundary.rkt:
;;
;;   +0  live-map pointer     (written for may-gc? entries)
;;   +8  world/process ctx pointer
;;   +16 saved scheme seg      +24 saved scheme slim
;;   +32 saved scheme sfp      +40 saved scheme heap-lim
;;   +48 saved scheme heap-ap  +56 reserved
;;
;; Every rt boundary entry has one trailing hidden raw 8-byte parameter: the
;; address of this boundary-state slot.  The compiler writes raw user args into
;; the rt callee frame parameter slots, fills the boundary-state, appends the
;; hidden state pointer, then switches x23..x27 through world-context and jumps
;; to the rt entry.
;;
;; The rt frame return address is the scheme call-site return label.  On rt
;; return the label recovers the boundary-state pointer from the still-present
;; rt entry frame hidden parameter slot, saves rt state, restores scheme
;; x23..x27 from the boundary-state, and stores x10 into dst.  No per-call state
;; is written into the global world-context; no mailbox/allocator/trampoline.

(provide emit-boundary-call
         emit-boundary-call-sequence)

(require racket/list
         "memory.rkt"
         "../ir.rkt"
         "../asm.rkt"
         "../frame.rkt"
         "../registers.rkt"
         "../types.rkt"
         "../boundary.rkt")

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

(define (load-at dst base off)
  (if (fits12? off)
      (list (asm-insn 'ld dst base off))
      (list (asm-insn 'li 'x31 off)
            (asm-insn 'add 'x31 base 'x31)
            (asm-insn 'ld dst 'x31 0))))

;; Normalized param descriptor: (off kind width).
(define (layout-params-normalized layout)
  (for/list ([p (in-list (frame-layout-params layout))])
    (list (cadr p) (caddr p) (cadddr p))))

(define (desc-field d key)
  (define p (assq key (cdr d)))
  (and p (cadr p)))

(define (external-params-normalized export)
  (for/list ([p (in-list (rt-abi-export-params export))])
    (list (desc-field p 'offset)
          (desc-field p 'kind)
          (desc-field p 'width))))

(define (export-for-label boundary-abi label)
  (findf (lambda (e)
           (and (rt-abi-export? e)
                (equal? (rt-abi-export-label e) label)))
         boundary-abi))

;; Resolve the rt callee shape from the compile-time rt-abi-export table when
;; available (supports independently compiled rt worlds); fall back to the
;; in-module frame-layout for combined builds.  If both are present they must
;; agree.
(define (resolve-callee target-label code-info boundary-abi)
  (define export (export-for-label boundary-abi target-label))
  (define info (hash-ref code-info target-label #f))
  (cond
    [export
     (define frame-size (rt-abi-export-frame-size export))
     (define eparams (external-params-normalized export))
     (when info
       (define layout (cdr info))
       (define lparams (layout-params-normalized layout))
       (unless (and (= frame-size (frame-layout-size layout))
                    (equal? eparams lparams))
         (errorf 'emit
                 "boundary-call ~a rt-abi-export disagrees with module layout: export ~a/~a layout ~a/~a"
                 target-label frame-size eparams
                 (frame-layout-size layout) lparams)))
     (values frame-size eparams)]
    [info
     (when (core-fun-scheme? (car info))
       (errorf 'emit "boundary-call target ~a is not an rt function"
               target-label))
     (define layout (cdr info))
     (values (frame-layout-size layout) (layout-params-normalized layout))]
    [else
     (define intrinsic (intrinsic-boundary-export target-label))
     (cond
       [intrinsic
        (values (rt-abi-export-frame-size intrinsic)
                (external-params-normalized intrinsic))]
       [else
        (errorf 'emit
                "boundary-call to unknown rt entry ~a (no rt-abi-export or module layout)"
                target-label)])]))

(define (emit-boundary-call-sequence fun layout code-info boundary-abi
                                     target-label state-slot-id live-map-label
                                     ret-address rands flags)
  (define state-off (slot-off! layout state-slot-id))
  (define-values (rt-frame-size params)
    (resolve-callee target-label code-info boundary-abi))
  (unless (= (length params) (add1 (length rands)))
    (errorf 'emit
            "boundary-call ~a expects ~a user args plus 1 hidden boundary-state param, rt has ~a params"
            target-label (length rands) (length params)))
  (define user-params (drop-right params 1))
  (define hidden-param (last params))
  (unless (and (eq? (cadr hidden-param) 'raw) (= (caddr hidden-param) 8))
    (errorf 'emit
            "boundary-call ~a hidden boundary-state param must be raw 8-byte, got ~a"
            target-label hidden-param))
  (define hidden-off (car hidden-param))
  (define leaf? (and (memq 'leaf flags) #t))

  ;; Build the rt callee frame while still in the scheme world so scheme args
  ;; can be loaded through the current scheme x27/sfp.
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
      (asm-insn 'la 'x30 (asm-sym boundary-rt-stack-label))
      (asm-insn 'addi 'x30 'x30 64)
      (asm-insn 'la 'x31 (asm-sym ret-address))
      (asm-insn 'sd 'x31 'x30 0)   ; rt SFP[0] = scheme return label
      (asm-insn 'sd 'x0 'x30 8)    ; rt SFP[1] = no-scan marker
      (asm-insn 'sd 'x0 'x30 16))  ; rt SFP[2] = parent offset 0
     arg-copy))

  ;; Fill the per-call boundary-state raw slot in the scheme caller frame.
  (define state-fill
    (append
     (address+ 'x29 abi-sfp state-off)
     (if leaf?
         '()
         (list
          (asm-insn 'la 'x31 (asm-sym live-map-label))
          (asm-insn 'sd 'x31 'x29 (boundary-state-offset 'live-map))))
     (list
      (asm-insn 'sd abi-ctx 'x29 (boundary-state-offset 'ctx))
      (asm-insn 'sd abi-seg 'x29 (boundary-state-offset 'scheme-seg))
      (asm-insn 'sd abi-slim 'x29 (boundary-state-offset 'scheme-slim))
      (asm-insn 'sd abi-sfp 'x29 (boundary-state-offset 'scheme-sfp))
      (asm-insn 'sd abi-seg-lim 'x29 (boundary-state-offset 'scheme-heap-lim))
      (asm-insn 'sd abi-seg-ap 'x29 (boundary-state-offset 'scheme-heap-ap))
      (asm-insn 'sd 'x0 'x29 (boundary-state-offset 'reserved)))
     ;; Pass boundary-state pointer as the hidden trailing rt parameter.
     (store-at 'x30 hidden-off 'x29 8)))

  ;; Load rt world state through the ctx pointer stored in the call's state.
  (define world-switch
    (append
     (list
      (asm-insn 'ld 'x31 'x29 (boundary-state-offset 'ctx))
      (asm-insn 'ld abi-seg 'x31 (world-context-offset 'rt-seg))
      (asm-insn 'ld abi-slim 'x31 (world-context-offset 'rt-slim))
      (asm-insn 'ld abi-sfp 'x31 (world-context-offset 'rt-sfp))
      (asm-insn 'ld abi-seg-lim 'x31 (world-context-offset 'rt-arena-lim))
      (asm-insn 'ld abi-seg-ap 'x31 (world-context-offset 'rt-arena-ap))
      ;; Fixed rt stack entry frame check.
      (asm-insn 'li 'x29 rt-frame-size)
      (asm-insn 'add 'x29 abi-sfp 'x29)
      (asm-insn 'bltu abi-slim 'x29 (asm-sym 'stack-fault))
      (asm-insn 'j (asm-sym target-label)))))

  (define recover-state
    (append
     (list (asm-insn 'la 'x29 (asm-sym boundary-rt-stack-label))
           (asm-insn 'addi 'x29 'x29 64))
     (load-at 'x29 'x29 hidden-off)))

  (define restore-world
    (append
     recover-state
     (list
      (asm-insn 'ld 'x31 'x29 (boundary-state-offset 'ctx))
      (asm-insn 'sd abi-seg 'x31 (world-context-offset 'rt-seg))
      (asm-insn 'sd abi-slim 'x31 (world-context-offset 'rt-slim))
      (asm-insn 'sd abi-seg-lim 'x31 (world-context-offset 'rt-arena-lim))
      (asm-insn 'sd abi-seg-ap 'x31 (world-context-offset 'rt-arena-ap))
      (asm-insn 'ld abi-ctx 'x29 (boundary-state-offset 'ctx))
      (asm-insn 'ld abi-seg 'x29 (boundary-state-offset 'scheme-seg))
      (asm-insn 'ld abi-slim 'x29 (boundary-state-offset 'scheme-slim))
      (asm-insn 'ld abi-sfp 'x29 (boundary-state-offset 'scheme-sfp))
      (asm-insn 'ld abi-seg-lim 'x29 (boundary-state-offset 'scheme-heap-lim))
      (asm-insn 'ld abi-seg-ap 'x29 (boundary-state-offset 'scheme-heap-ap)))))

  (append
   frame-build
   state-fill
   world-switch
   (list (asm-label ret-address))
   restore-world))

(define (emit-boundary-call fun layout globals code-info instr boundary-abi)
  (define args (core-instr-args instr))
  (define dst (car args))
  (define target-op (cadr args))
  (define sig (caddr args))
  (define flags (cadddr args))
  (define payload (cddddr args))   ; (state arg ... ret-label)
  (define state-op (car payload))
  (define ret-label (last args))
  (define rands (drop-right (cdr payload) 1))
  (unless (core-operand-code? target-op)
    (errorf 'emit "boundary-call target must be a code operand: ~a" target-op))
  (unless (boundary-flags-valid? flags)
    (errorf 'emit "boundary-call flags must be a subset of (leaf may-gc?): ~a"
            flags))
  (unless (core-operand-slot? state-op)
    (errorf 'emit "boundary-call state operand must be a frame slot: ~a" state-op))
  (define state-slot-id (core-operand-slot-id state-op))
  (define target-label (core-operand-code-label target-op))
  (unless (= (length sig) (length rands))
    (errorf 'emit "boundary-call ~a signature/argument count mismatch"
            target-label))
  (unless (boundary-sig-valid? sig)
    (errorf 'emit "boundary-call ~a sig must be raw scalar shapes: ~a"
            target-label sig))
  (define ret-address (qualify fun ret-label))
  (define live-map-label (scheme-live-map-label (core-fun-label fun) ret-label))
  (define sequence
    (emit-boundary-call-sequence fun layout code-info boundary-abi
                                 target-label state-slot-id live-map-label
                                 ret-address rands flags))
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
