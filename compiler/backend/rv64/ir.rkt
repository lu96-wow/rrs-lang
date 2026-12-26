#lang racket/base

;; Pre-register-allocation RV64 machine IR.
;;
;; This is deliberately its own data model rather than a pile of ordinary
;; riscv-compiler s-expressions with magic head symbols:
;;
;;   pcode    = blocks + optional explicit fallthrough facts
;;   pblock   = head label chains + typed items
;;   pitem    = one of:
;;                plabel / palign / ppad / pinstr   structural / concrete
;;                phome-load / phome-store / phome-addr
;;                                                  fixed-size virtual home access
;;                pframesize                        fixed-size frame-size load
;;                pbranch / pbranch-jal / pbranch-auipc
;;                pjump / pjump-auipc / pjump-indirect
;;                                                  non-returning control transfer
;;                pcall / pcall-auipc / pcall-indirect
;;                                                  call with explicit return
;;                                                  continuation label
;;                psafepoint                        explicit GC/runtime barrier
;;
;; Every item has a fixed allocation-independent byte size, so layout can run
;; before register allocation:
;;
;;   - concrete instructions keep the external riscv-compiler size (li/la/etc.);
;;   - home-load / home-store / home-addr are always 4 bytes;
;;   - control forms have fixed 4 / 8 / 12 byte sizes;
;;   - long forms that need a temporary carry a logical register (pvreg), which
;;     the later register allocator colors like any other short-lived vreg.
;;
;; Calls carry their return continuation label explicitly.  This keeps pcode
;; CFG independent of physical adjacency and lets emitters model ABI returns
;; whose return_pc is stored in the frame header rather than in the link
;; register.  Non-returning indirect transfers (returns, indirect tail calls,
;; continuation resumes) use pjump-indirect; no control transfer is hidden in
;; pinstr.
;;
;; Slot-home expansion is currently limited to signed 12-bit frame offsets;
;; lower.rkt reports a clear error otherwise.

(provide
 (struct-out pvreg)
 (struct-out home-reg)
 (struct-out home-slot)
 (struct-out plabel)
 (struct-out palign)
 (struct-out ppad)
 (struct-out pinstr)
 (struct-out phome-load)
 (struct-out phome-store)
 (struct-out phome-addr)
 (struct-out pframesize)
 (struct-out pbranch)
 (struct-out pbranch-jal)
 (struct-out pbranch-auipc)
 (struct-out pjump)
 (struct-out pjump-auipc)
 (struct-out pjump-indirect)
 (struct-out pcall)
 (struct-out pcall-auipc)
 (struct-out pcall-indirect)
 (struct-out psafepoint)
 (struct-out pfall)
 (struct-out pblock)
 (struct-out pcode)

 pitem?
 pcontrol?
 pitem-control?
 pcall-like?
 pitem-barrier?
 pitem-continuation
 pcontinuation-path
 pcontrol-level
 pcontrol-target
 pcontrol-target-path
 pitem-size
 pitem-pvregs
 pcode-pvregs)

(require racket/list
         racket/set
         "../../../refs/racket-s-compiler/riscv/riscv-compiler/api.rkt"
         "frame.rkt")

;; ---------------------------------------------------------------------------
;; logical registers and resolved homes

;; Unallocated virtual register.  ID may be an integer or any opaque key; the
;; backend can use e.g. (function-id . index) to keep per-function namespaces.
(struct pvreg (id) #:transparent)

;; Resolved after register allocation for lowering.
(struct home-reg (reg) #:transparent)
(struct home-slot (offset) #:transparent)

;; ---------------------------------------------------------------------------
;; items

(struct plabel (path) #:transparent)
(struct palign (bytes) #:transparent) ; align to byte boundary at layout time
(struct ppad (bytes) #:transparent)   ; explicit fixed padding bytes
;; Concrete RV64 instruction or fixed-size pseudo form (li / la-pcrel / ...).
;; pinstr must not contain control transfers or calls; convert.rkt enforces
;; that boundary when lifting external instruction fragments.
(struct pinstr (item) #:transparent)

;; Value vreg home access, always exactly 4 bytes after lowering.
(struct phome-load (vreg reg) #:transparent)
(struct phome-store (vreg reg) #:transparent)
;; Address of a value's frame-slot home, always 4 bytes after lowering.  The
;; target pvreg must receive a slot home (register homes have no address).
(struct phome-addr (vreg reg) #:transparent)
;; Fixed-size runtime frame-size load (lowered after RA when final frame size is
;; known).  KEY identifies the owning function; REG is a physical scratch reg.
(struct pframesize (key reg) #:transparent)

;; Logical direct control transfers: the emitter only creates the short forms.
(struct pbranch (cond rs1 rs2 target) #:transparent)       ; (beq target rs1 rs2), 4B
;; Non-returning direct jump (jal x0 target).  There is no link-register call
;; semantics here: real calls are pcall* forms only.
(struct pjump (target) #:transparent)                      ; (jal zero target), 4B

;; Long forms produced by relaxation.
(struct pbranch-jal (cond rs1 rs2 target) #:transparent)   ; 8B
;; SCRATCH is a pvreg allocated by the post-layout register allocator.
(struct pbranch-auipc (scratch cond rs1 rs2 target) #:transparent) ; 12B
;; Non-returning long jump; BASE is a pvreg allocated by the RA pass.
(struct pjump-auipc (base target) #:transparent)           ; 8B

;; Non-returning indirect transfer (jalr zero reg 0): returns, indirect tail
;; calls, continuation resume/abort/apply transfers.  REG is a physical
;; register.  CONT is either #f (no local successor) or a label path used only
;; as a CFG continuation edge when the transfer resumes at a statically known
;; label (for example a prompt-return trampoline).
(struct pjump-indirect (reg cont) #:transparent)           ; 4B

;; Call-like control transfers.  CONT is the return-continuation label path;
;; calls are barriers and always have a continuation edge to CONT.
(struct pcall (target cont) #:transparent)                 ; (jal zero target), 4B
(struct pcall-auipc (base target cont) #:transparent)      ; 8B, x0 link
(struct pcall-indirect (reg cont) #:transparent)           ; (jalr zero reg 0), 4B

;; Explicit GC/runtime safepoint marker: (site-id, kind).  It is a zero-byte
;; pcode item and a barrier for pcode liveness/home allocation.
(struct psafepoint (site-id kind) #:transparent)

;; Symbolic-target control forms subject to branch/call relaxation.
(define (pcontrol? x)
  (or (pbranch? x) (pbranch-jal? x) (pbranch-auipc? x)
      (pjump? x) (pjump-auipc? x)
      (pcall? x) (pcall-auipc? x)))

;; Every item that encodes a control transfer or call, including fixed-size
;; indirect forms.  Used where item-local pvregs must be collected.
(define (pitem-control? x)
  (or (pcontrol? x) (pjump-indirect? x) (pcall-indirect? x)))

;; All real calls (including indirect and relaxation-widened calls) are
;; call-like barriers with an explicit continuation edge.
(define (pcall-like? x)
  (or (pcall? x) (pcall-auipc? x) (pcall-indirect? x)))

(define (pitem-barrier? x)
  (or (pcall-like? x) (psafepoint? x)))

;; Return-continuation datum attached to control items, or #f when absent.
(define (pitem-continuation x)
  (cond
    [(pcall? x) (pcall-cont x)]
    [(pcall-auipc? x) (pcall-auipc-cont x)]
    [(pcall-indirect? x) (pcall-indirect-cont x)]
    [(pjump-indirect? x) (pjump-indirect-cont x)]
    [else #f]))

;; Normalize a continuation datum to a label path.  A non-#f malformed label
;; is an IR construction error, not a silent fallthrough.
(define (pcontinuation-path x)
  (define raw (pitem-continuation x))
  (cond
    [(not raw) #f]
    [else
     (define p (normalize-path raw))
     (unless p
       (error 'rv64-backend "invalid control continuation: ~s" raw))
     p]))

;; Control-transfer queries live in the IR layer so relax/lower share one
;; definition of level/target.
(define (pcontrol-level x)
  (cond
    [(pbranch? x) 'b]
    [(pbranch-jal? x) 'branch-jal]
    [(pbranch-auipc? x) 'branch-auipc]
    [(pjump? x) 'jump]
    [(pjump-auipc? x) 'jump-auipc]
    [(pcall? x) 'call-jal]
    [(pcall-auipc? x) 'call-auipc]
    [else (error 'rv64-backend "not a control item: ~s" x)]))

(define (pcontrol-target x)
  (cond
    [(pbranch? x) (pbranch-target x)]
    [(pbranch-jal? x) (pbranch-jal-target x)]
    [(pbranch-auipc? x) (pbranch-auipc-target x)]
    [(pjump? x) (pjump-target x)]
    [(pjump-auipc? x) (pjump-auipc-target x)]
    [(pcall? x) (pcall-target x)]
    [(pcall-auipc? x) (pcall-auipc-target x)]
    [else (error 'rv64-backend "not a control item: ~s" x)]))

(define (pcontrol-target-path x)
  (define p (normalize-path (pcontrol-target x)))
  (unless p
    (error 'rv64-backend "invalid control target: ~s" (pcontrol-target x)))
  p)

(define (pitem? x)
  (or (plabel? x) (palign? x) (ppad? x) (pinstr? x)
      (phome-load? x) (phome-store? x) (phome-addr? x)
      (pframesize? x) (pcontrol? x)
      (pjump-indirect? x) (pcall-indirect? x)
      (psafepoint? x)))

;; ---------------------------------------------------------------------------
;; program shape

(struct pfall (from to) #:transparent)
(struct pblock (labels items) #:transparent) ; labels: list of label paths
(struct pcode (blocks falls) #:transparent)

;; ---------------------------------------------------------------------------
;; fixed sizes

(define branch-jal-size 8)
(define branch-auipc-size 12)
(define jump-auipc-size 8)
(define home-access-size 4)

(define (frame-size-item-size-for size-source it)
  (cond
    [(exact-nonnegative-integer? size-source) size-source]
    [(hash? size-source)
     (hash-ref size-source (pframesize-key it)
               (lambda ()
                 (error 'rv64-backend
                        "no end-of-pipeline frame-size item size for function ~s"
                        (pframesize-key it))))]
    [else (error 'rv64-backend "invalid frame-size item size source: ~s"
                 size-source)]))

(define (pitem-size target it [frame-size-item-size default-frame-size-item-size])
  (cond
    [(plabel? it) 0]
    [(psafepoint? it) 0]
    [(palign? it) #f]              ; computed from current address by layout
    [(ppad? it) (ppad-bytes it)]
    [(pinstr? it) (item-size target (pinstr-item it))]
    [(phome-load? it) home-access-size]
    [(phome-store? it) home-access-size]
    [(phome-addr? it) home-access-size]
    [(pframesize? it) (frame-size-item-size-for frame-size-item-size it)]
    [(pbranch? it) 4]
    [(pjump? it) 4]
    [(pjump-indirect? it) 4]
    [(pcall? it) 4]
    [(pcall-indirect? it) 4]
    [(pbranch-jal? it) branch-jal-size]
    [(pbranch-auipc? it) branch-auipc-size]
    [(pjump-auipc? it) jump-auipc-size]
    [(pcall-auipc? it) jump-auipc-size]
    [else (error 'rv64-backend "unknown pre-RA item: ~s" it)]))

;; ---------------------------------------------------------------------------
;; logical register queries

(define (collect-pvregs x out)
  (cond
    [(pvreg? x) (set-add out x)]
    [(phome-load? x) (set-add out (phome-load-vreg x))]
    [(phome-store? x) (set-add out (phome-store-vreg x))]
    [(phome-addr? x) (set-add out (phome-addr-vreg x))]
    [(pbranch-auipc? x) (collect-pvregs (pbranch-auipc-scratch x) out)]
    [(pjump-auipc? x) (collect-pvregs (pjump-auipc-base x) out)]
    [(pjump-indirect? x) (collect-pvregs (pjump-indirect-reg x) out)]
    [(pcall-auipc? x) (collect-pvregs (pcall-auipc-base x) out)]
    [(pcall-indirect? x) (collect-pvregs (pcall-indirect-reg x) out)]
    [(pinstr? x) (collect-pvregs (pinstr-item x) out)]
    [(pitem? x) out]
    [(pair? x)
     (for/fold ([acc out]) ([e (in-list x)])
       (collect-pvregs e acc))]
    [else out]))

(define (pitem-pvregs it)
  (set->list (collect-pvregs it (set))))

(define (pcode-pvregs code)
  (set->list
   (for/fold ([acc (set)]) ([b (in-list (pcode-blocks code))])
     (collect-pvregs (pblock-labels b)
                     (for/fold ([acc* acc]) ([it (in-list (pblock-items b))])
                       (collect-pvregs it acc*))))))
