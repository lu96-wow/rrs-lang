#lang racket/base

;; L2 frame plan for the srt backend (24B scheme-style frame header).
;;
;; Original slots are laid out once; the home pool begins after them.  L5 pcode
;; home allocation owns all vreg homes and final frame sizes.

(provide (struct-out srt-pre-frame-plan)
         srt-frame-policy
         build-srt-pre-frame-plan
         srt-pvreg-for-vreg
         srt-vreg-id-of-pvreg)

(require racket/list
         racket/vector
         "../../compiler/common/api.rkt"
         "../../compiler/backend/rt/ir.rkt"
         "../../compiler/backend/rt/frame.rkt"
         "../../compiler/backend/rv64/frame.rkt"
         "../../compiler/backend/rv64/ir.rkt"
         "../abi/api.rkt"
         "frame.rkt")

(define srt-frame-policy
  (make-frame-policy #:name 'srt-scheme-frame
                     #:frame-alignment abi-frame-alignment
                     #:header-bytes abi-scheme-frame-header-bytes
                     #:return-offset abi-scheme-frame-return-offset
                     #:parent-offset abi-scheme-frame-parent-offset
                     #:return-gc-info-offset abi-scheme-frame-return-gc-info-offset
                     #:param-start-offset abi-scheme-frame-header-bytes
                     #:slot-class-default 'value
                     #:home-slot-size 8
                     #:frame-size-item-size 8
                     #:home-slot-max-offset 2047))

(struct srt-pre-frame-plan
  (function
   frame-layout
   original-slot-count
   original-frame-bytes
   home-area-start-offset
   frame-plan
   fn-key)
  #:transparent)

(define (srt-pvreg-for-vreg plan vid)
  (pvreg (list 'srt-vreg (srt-pre-frame-plan-fn-key plan) vid)))

(define (srt-vreg-id-of-pvreg pv)
  (define id (pvreg-id pv))
  (and (list? id)
       (= (length id) 3)
       (eq? (first id) 'srt-vreg)
       (let ([vid (third id)])
         (and (exact-nonnegative-integer? vid) vid))))

(define (build-srt-pre-frame-plan fn liveness fn-key)
  (unless (lir-function? fn)
    (error 'srt-frame "expected lir-function, got ~s" fn))
  (define name (lir-function-name fn))
  (define fl (build-srt-frame-layout fn))
  (define original-slot-count (vector-length (lir-function-slots fn)))
  (define original-frame-bytes (frame-layout-size fl))
  (define frame-plan
    (make-frame-layout-plan
     #:function-key name
     #:frame-policy srt-frame-policy
     #:original-frame-layout fl
     #:original-slot-count original-slot-count
     #:original-frame-bytes original-frame-bytes
     #:home-area-start-offset original-frame-bytes
     #:fn-key fn-key
     #:pvreg-namespace 'srt))
  (srt-pre-frame-plan fn fl original-slot-count original-frame-bytes
                      original-frame-bytes frame-plan fn-key))
