#lang racket/base

;; Shared printable data-item constructors for the image data segment.
;;
;; Data item fields are always 8 bytes here.  `data-rel-ref` emits a
;; position-independent base-relative pointer (the difference of two labels is
;; invariant under the image load address).

(provide u64
         data-word
         data-rel-ref
         data-label-def)

(require "../asm-upstream.rkt")

(define (u64 n)
  (if (and (exact-integer? n) (< n 0))
      (+ n (expt 2 64))
      n))

(define (data-word n)
  (list 'value 8 (u64 n)))

(define (data-label-def label)
  (list 'label label))

(define (data-rel-ref target base)
  (list 'value 8
        (list '- (asm-label-chain target) (asm-label-chain base))))
