#lang racket/base

;; RV64 frame sizing and function-label helpers.
;;
;; Capacity comes from rt LIR assignment/regalloc (see backend/rt/assign.rkt);
;; this module turns an allocated slot count into an aligned frame size and owns
;; the canonical function entry label.

(provide frame-size-for-slots
         slot-offset
         scheme-frame-slot-offset
         scheme-frame-param-offset
         scheme-frame-size-for-slots
         entry-label
         align-up)

(require "../../abi/api.rkt")

(define frame-header-bytes abi-frame-header-bytes)

(define (align-up n align)
  (let* ([a (max 1 align)]
         [r (modulo n a)])
    (if (zero? r) n (+ n (- a r)))))

(define (slot-offset index)
  (+ frame-header-bytes (* riscv64-word-bytes index)))

(define (frame-size-for-slots slot-count)
  (unless (and (exact-nonnegative-integer? slot-count))
    (raise-argument-error 'frame-size-for-slots
                          "exact-nonnegative-integer?" slot-count))
  (align-up (slot-offset slot-count) abi-frame-alignment))

;; Scheme ABI v2: 24-byte frame header, slots start at 24 + 8*i, 16B aligned.
(define (scheme-frame-slot-offset index)
  (abi-scheme-frame-slot-offset index))

(define (scheme-frame-param-offset index)
  (scheme-frame-slot-offset index))

(define (scheme-frame-size-for-slots slot-count)
  (abi-scheme-frame-size-for-slots slot-count))

(define (entry-label name)
  (string->symbol (format "rt_fn_~a" name)))
