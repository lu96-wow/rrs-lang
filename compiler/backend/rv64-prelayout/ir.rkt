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
;;                phome-load / phome-store          fixed-size virtual home access
;;                pbranch / pbranch-jal / pbranch-auipc
;;                pjal / pjump-auipc                control transfer forms
;;
;; Every item has a fixed allocation-independent byte size, so layout can run
;; before register allocation:
;;
;;   - concrete instructions keep the external riscv-compiler size (li/la/etc.);
;;   - home-load / home-store are always 4 bytes: reg-reg move or slot load/store;
;;   - control forms have fixed 4 / 8 / 12 byte sizes;
;;   - long forms that need a temporary carry a logical register (pvreg), which
;;     the later register allocator colors like any other short-lived vreg.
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
 (struct-out pframesize)
 (struct-out pbranch)
 (struct-out pbranch-jal)
 (struct-out pbranch-auipc)
 (struct-out pjal)
 (struct-out pjump-auipc)
 (struct-out pfall)
 (struct-out pblock)
 (struct-out pcode)

 pitem?
 pcontrol?
 pcontrol-level
 pcontrol-target
 pcontrol-target-path
 pitem-size
 pitem-pvregs
 pcode-pvregs)

(require racket/list
         racket/set
         "../../../refs/racket-s-compiler/riscv/riscv-compiler/api.rkt")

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
(struct pinstr (item) #:transparent)

;; Value vreg home access, always exactly 4 bytes after lowering.
(struct phome-load (vreg reg) #:transparent)
(struct phome-store (vreg reg) #:transparent)
;; Fixed-size runtime frame-size load (lowered after RA when final frame size is
;; known).  KEY identifies the owning function; REG is a physical scratch reg.
(struct pframesize (key reg) #:transparent)

;; Logical control transfers: the emitter only creates the short forms.
(struct pbranch (cond rs1 rs2 target) #:transparent)       ; (beq target rs1 rs2), 4B
(struct pjal (link target) #:transparent)                  ; (jal link target), 4B

;; Long forms produced by relaxation.
(struct pbranch-jal (cond rs1 rs2 target) #:transparent)   ; 8B
;; SCRATCH is a pvreg allocated by the post-layout register allocator.
(struct pbranch-auipc (scratch cond rs1 rs2 target) #:transparent) ; 12B
;; BASE is either the physical link register or a pvreg when link is x0.
(struct pjump-auipc (link base target) #:transparent)      ; 8B

(define (pcontrol? x)
  (or (pbranch? x) (pbranch-jal? x) (pbranch-auipc? x)
      (pjal? x) (pjump-auipc? x)))

;; Control-transfer queries live in the IR layer so relax/lower share one
;; definition of level/target.
(define (pcontrol-level x)
  (cond
    [(pbranch? x) 'b]
    [(pbranch-jal? x) 'branch-jal]
    [(pbranch-auipc? x) 'branch-auipc]
    [(pjal? x) 'jal]
    [(pjump-auipc? x) 'jump-auipc]
    [else (error 'rv64-prelayout "not a control item: ~s" x)]))

(define (pcontrol-target x)
  (cond
    [(pbranch? x) (pbranch-target x)]
    [(pbranch-jal? x) (pbranch-jal-target x)]
    [(pbranch-auipc? x) (pbranch-auipc-target x)]
    [(pjal? x) (pjal-target x)]
    [(pjump-auipc? x) (pjump-auipc-target x)]
    [else (error 'rv64-prelayout "not a control item: ~s" x)]))

(define (pcontrol-target-path x)
  (define p (normalize-path (pcontrol-target x)))
  (unless p
    (error 'rv64-prelayout "invalid control target: ~s" (pcontrol-target x)))
  p)

(define (pitem? x)
  (or (plabel? x) (palign? x) (ppad? x) (pinstr? x)
      (phome-load? x) (phome-store? x) (pframesize? x)
      (pcontrol? x)))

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

(define (pitem-size target it)
  (cond
    [(plabel? it) 0]
    [(palign? it) #f]              ; computed from current address by layout
    [(ppad? it) (ppad-bytes it)]
    [(pinstr? it) (item-size target (pinstr-item it))]
    [(phome-load? it) home-access-size]
    [(phome-store? it) home-access-size]
    [(pframesize? it) 4]
    [(pbranch? it) 4]
    [(pjal? it) 4]
    [(pbranch-jal? it) branch-jal-size]
    [(pbranch-auipc? it) branch-auipc-size]
    [(pjump-auipc? it) jump-auipc-size]
    [else (error 'rv64-prelayout "unknown pre-RA item: ~s" it)]))

;; ---------------------------------------------------------------------------
;; logical register queries

(define (collect-pvregs x out)
  (cond
    [(pvreg? x) (set-add out x)]
    [(phome-load? x) (set-add out (phome-load-vreg x))]
    [(phome-store? x) (set-add out (phome-store-vreg x))]
    [(pbranch-auipc? x) (collect-pvregs (pbranch-auipc-scratch x) out)]
    [(pjump-auipc? x) (collect-pvregs (pjump-auipc-base x) out)]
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
