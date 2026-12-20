#lang racket/base

;; Register partitions for the rebuilt backend.
;;
;; The candidate list is a fixed-order s-exp, not a hash iteration order.
;; Spill scratch and emitter scratch are disjoint from candidates.
;;
;; The fixed roles are the shared frame/segmented-stack skeleton plus the
;; single-value return register.  x25/x26 are the stack-segment arena bump
;; allocator interface supplied by the runtime; they are not a language GC
;; allocator.  rt has no GC.

(provide abi-zero abi-rv abi-ctx
         abi-seg abi-slim abi-seg-lim abi-seg-ap abi-sfp
         abi-fixed-role-registers
         abi-fixed-role-register?
         allocation-registers
         spill-scratch-registers
         emitter-scratch-registers
         call-scratch-registers
         relax-scratch
         candidate-registers?
         register-sets-disjoint?)

(define abi-zero 'x0)
(define abi-rv   'x10)
;; Per-process runtime/world context pointer (scheme/runtime fixed role).
(define abi-ctx  'x22)
(define abi-seg  'x23)
(define abi-slim 'x24)
(define abi-seg-lim 'x25)
(define abi-seg-ap  'x26)
(define abi-sfp  'x27)

;; Registers that must survive arbitrary rt code and therefore cannot be
;; clobbered by inline asm fixed-reg bindings.
(define abi-fixed-role-registers
  (list abi-ctx abi-seg abi-slim abi-seg-lim abi-seg-ap abi-sfp))

(define (abi-fixed-role-register? p)
  (and (memq p abi-fixed-role-registers) #t))

(define allocation-registers
  '(x8 x9
    x10 x11 x12 x13 x14 x15 x16 x17
    x18 x19 x20 x21
    x28))

(define spill-scratch-registers '(x5 x6 x7))
(define emitter-scratch-registers '(x29 x30 x31))
;; Non-ABI scratch reserved for dynamic call descriptor/frame work.
(define call-scratch-registers '(x1 x2 x3 x4))

;; Scratch register used by relaxed long branches/jumps.  It is an emitter
;; scratch, so it is never allocated to a live vreg across a control transfer.
(define relax-scratch 'x31)

(define (candidate-registers? p)
  (and (memq p allocation-registers) #t))

(define (register-sets-disjoint? a b)
  (for/and ([x (in-list a)]) (not (memq x b))))
