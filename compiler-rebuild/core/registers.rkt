#lang racket/base

;; Register partitions for the rebuilt backend.
;;
;; The candidate list is a fixed-order s-exp, not a hash iteration order.
;; Spill scratch and emitter scratch are disjoint from candidates.

(provide abi-zero abi-rv
         abi-seg abi-slim abi-lim abi-ap abi-sfp
         allocation-registers
         spill-scratch-registers
         emitter-scratch-registers
         candidate-registers?
         register-sets-disjoint?)

;; rt-abi / scheme-abi fixed roles.  `rv` (x10) is the single-value return
;; register at call/return boundaries; otherwise it is an ordinary scratch
;; candidate.  sp/ra are not ABI roles.
(define abi-zero 'x0)
(define abi-rv   'x10)
(define abi-seg  'x23)
(define abi-slim 'x24)
(define abi-lim  'x25)
(define abi-ap   'x26)
(define abi-sfp  'x27)

(define allocation-registers
  '(x8 x9
    x10 x11 x12 x13 x14 x15 x16 x17
    x18 x19 x20 x21 x22
    x28))

(define spill-scratch-registers '(x5 x6 x7))
(define emitter-scratch-registers '(x29 x30 x31))

(define (candidate-registers? p)
  (and (memq p allocation-registers) #t))

(define (register-sets-disjoint? a b)
  (for/and ([x (in-list a)]) (not (memq x b))))
