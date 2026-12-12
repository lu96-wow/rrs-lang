#lang racket/base

;; Machine IR after allocation.
;;
;; BIR itself never carries allocation state.  The allocator produces a
;; slot-allocation for each code; lowering then pairs the (possibly rewritten)
;; BIR code with that allocation.  Backend consumes machine-module only.

(provide (struct-out slot-allocation)
         (struct-out machine-code)
         (struct-out machine-module)
         slot-home-map-at
         slot-home-at)

(require racket/list
         "bir.rkt")

;; regs          : hash slot -> preg
;; instr-homes   : hash (eq?) instr -> hash slot -> preg | #f
;;                 缺失的指令回退到 regs；hash 存在但 slot 不在其中也回退。
(struct slot-allocation (regs instr-homes) #:transparent)

;; code          : BIR code with final layout (native asm after lower)
;; slot-alloc    : slot-allocation for this code
(struct machine-code (code slot-alloc) #:transparent)

(struct machine-module (path globals codes) #:transparent)

(define (slot-home-map-at alloc i)
  (hash-ref (slot-allocation-instr-homes alloc) i #f))

(define (slot-home-at alloc i s)
  (define h (slot-home-map-at alloc i))
  (if h
      (hash-ref h s #f)
      (hash-ref (slot-allocation-regs alloc) s #f)))
