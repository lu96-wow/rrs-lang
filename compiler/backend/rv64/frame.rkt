#lang racket/base

;; Shared frame policy / frame layout plan / final frame facts.
;;
;; L2 fixes only the original ABI slots and the start of the home pool.
;; L5 computes the final home-slot count and frame size after pcode home
;; allocation.  All language backends (rt / srt / scheme) share these types.

(provide (struct-out frame-policy)
         (struct-out frame-layout-plan)
         (struct-out frame-facts)
         default-frame-policy
         make-frame-policy
         make-frame-layout-plan
         frame-layout-plan-home-offset
         frame-layout-plan-home-slot-count-limit
         finalize-frame-facts
         frame-facts-frame-size
         frame-facts-slot-count
         frame-facts-home-area-start-offset
         frame-facts-home-slot-count
         default-frame-size-item-size
         default-home-slot-size
         default-home-slot-max-offset)

(define default-frame-size-item-size 8)
(define default-home-slot-size 8)
(define default-home-slot-max-offset 2047) ; signed 12-bit load/store immediate

(define (frame-align-up n a)
  (define a* (max 1 a))
  (* a* (quotient (+ n a* -1) a*)))

;; Language/ABI differences are represented as policy values, never by copying
;; the layout/relax/allocation/lowering code per language.
(struct frame-policy
  (name
   frame-alignment
   header-bytes
   return-offset
   parent-offset
   return-gc-info-offset
   param-start-offset
   slot-class-default
   home-slot-size
   frame-size-item-size
   home-slot-max-offset)
  #:transparent)

(define (make-frame-policy #:name name
                           #:frame-alignment frame-alignment
                           #:header-bytes header-bytes
                           #:return-offset return-offset
                           #:parent-offset parent-offset
                           #:return-gc-info-offset [return-gc-info-offset #f]
                           #:param-start-offset param-start-offset
                           #:slot-class-default [slot-class-default 'raw]
                           #:home-slot-size [home-slot-size default-home-slot-size]
                           #:frame-size-item-size [frame-size-item-size default-frame-size-item-size]
                           #:home-slot-max-offset [home-slot-max-offset default-home-slot-max-offset])
  (unless (and (exact-positive-integer? home-slot-size)
               (memq frame-size-item-size '(4 8))
               (exact-positive-integer? home-slot-max-offset))
    (error 'make-frame-policy "invalid frame policy sizes"))
  (frame-policy name frame-alignment header-bytes return-offset parent-offset
                return-gc-info-offset param-start-offset slot-class-default
                home-slot-size frame-size-item-size home-slot-max-offset))

(define default-frame-policy
  (make-frame-policy #:name 'rv64-generic
                     #:frame-alignment 16
                     #:header-bytes 16
                     #:return-offset 0
                     #:parent-offset 8
                     #:param-start-offset 16))

;; L2 output: original slots are permanent; home-area-start-offset is the first
;; byte available to the L5 home pool and is never derived from vreg 0.
(struct frame-layout-plan
  (function-key
   frame-policy
   original-frame-layout
   original-slot-count
   original-frame-bytes
   home-area-start-offset
   fn-key
   pvreg-namespace)
  #:transparent)

(define (make-frame-layout-plan #:function-key function-key
                                #:frame-policy policy
                                #:original-frame-layout original-frame-layout
                                #:original-slot-count original-slot-count
                                #:original-frame-bytes original-frame-bytes
                                #:home-area-start-offset home-area-start-offset
                                #:fn-key [fn-key function-key]
                                #:pvreg-namespace [pvreg-namespace #f])
  (frame-layout-plan function-key policy original-frame-layout
                     original-slot-count original-frame-bytes
                     home-area-start-offset fn-key pvreg-namespace))

(define (frame-layout-plan-home-offset plan ordinal)
  (define policy (frame-layout-plan-frame-policy plan))
  (+ (frame-layout-plan-home-area-start-offset plan)
     (* ordinal (frame-policy-home-slot-size policy))))

(define (frame-layout-plan-home-slot-count-limit plan)
  (define policy (frame-layout-plan-frame-policy plan))
  (define start (frame-layout-plan-home-area-start-offset plan))
  (define max-off (frame-policy-home-slot-max-offset policy))
  (if (> start max-off)
      0
      (add1 (quotient (- max-off start)
                      (frame-policy-home-slot-size policy)))))

;; L5 output: final frame facts derived only from the original plan + final
;; home allocation.
(struct frame-facts
  (function-key
   frame-policy
   original-slot-count
   original-frame-bytes
   home-area-start-offset
   home-slot-count
   slot-count
   frame-size)
  #:transparent)

(define (finalize-frame-facts plan home-slot-count #:original-slot-count [orig-count #f])
  (define policy (frame-layout-plan-frame-policy plan))
  (define start (frame-layout-plan-home-area-start-offset plan))
  (define hs (frame-policy-home-slot-size policy))
  (define orig-slots (or orig-count
                         (frame-layout-plan-original-slot-count plan)))
  (define frame-size
    (frame-align-up (+ start (* home-slot-count hs))
              (frame-policy-frame-alignment policy)))
  (frame-facts (frame-layout-plan-function-key plan)
               policy
               orig-slots
               (frame-layout-plan-original-frame-bytes plan)
               start
               home-slot-count
               (+ orig-slots home-slot-count)
               frame-size))
