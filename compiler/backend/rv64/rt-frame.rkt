#lang racket/base

;; L2 frame planning for the rt backend (16B raw frame header).
;;
;; Only the original ABI slots are laid out here.  No vreg home slots are
;; preallocated: the shared L5 pcode allocator decides every pvreg's final
;; register/slot home and frame size after relaxation.

(provide (struct-out pre-frame-plan)
         rt-frame-policy
         build-pre-frame-plan
         pvreg-for-vreg
         vreg-id-of-pvreg)

(require racket/list
         racket/vector
         "../../common/api.rkt"
         "../../abi/api.rkt"
         "../rt/ir.rkt"
         "../rt/frame.rkt"
         "frame.rkt"
         "ir.rkt")

(define rt-frame-policy
  (make-frame-policy #:name 'rt-raw
                     #:frame-alignment abi-frame-alignment
                     #:header-bytes abi-frame-header-bytes
                     #:return-offset abi-frame-return-offset
                     #:parent-offset abi-frame-parent-offset
                     #:param-start-offset abi-frame-header-bytes
                     #:slot-class-default 'raw
                     #:home-slot-size 8
                     #:frame-size-item-size 8
                     #:home-slot-max-offset 2047))

(struct pre-frame-plan
  (function
   frame-layout
   original-slot-count
   original-frame-bytes
   home-area-start-offset
   frame-plan
   fn-key)
  #:transparent)

(define (pvreg-for-vreg plan vid)
  (pvreg (list 'vreg (pre-frame-plan-fn-key plan) vid)))

(define (vreg-id-of-pvreg pv)
  (define id (pvreg-id pv))
  (and (list? id)
       (= (length id) 3)
       (eq? (first id) 'vreg)
       (let ([vid (third id)]) (and (exact-nonnegative-integer? vid) vid))))

(define (build-pre-frame-plan fn liveness fn-key)
  (unless (lir-function? fn)
    (error 'rt-frame "expected lir-function, got ~s" fn))
  (define name (lir-function-name fn))
  (define fl (build-frame-layout fn))
  (define original-slot-count (vector-length (lir-function-slots fn)))
  (define original-frame-bytes (frame-layout-size fl))
  (define frame-plan
    (make-frame-layout-plan
     #:function-key name
     #:frame-policy rt-frame-policy
     #:original-frame-layout fl
     #:original-slot-count original-slot-count
     #:original-frame-bytes original-frame-bytes
     #:home-area-start-offset original-frame-bytes
     #:fn-key fn-key
     #:pvreg-namespace 'rt))
  (pre-frame-plan fn fl original-slot-count original-frame-bytes
                  original-frame-bytes frame-plan fn-key))
