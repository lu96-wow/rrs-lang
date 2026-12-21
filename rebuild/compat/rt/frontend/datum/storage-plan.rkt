#lang racket/base

;; rt storage-plan data shapes.

(provide
 storage-plan? make-storage-plan
 storage-plan-vregs storage-plan-slots storage-plan-params storage-plan-sret
 storage-plan-module? make-storage-plan-module storage-plan-module-entries
 plan-vreg? make-plan-vreg
 plan-vreg-id plan-vreg-key plan-vreg-type plan-vreg-kind plan-vreg-name
 plan-slot? make-plan-slot
 plan-slot-id plan-slot-key plan-slot-kind plan-slot-type plan-slot-name
 plan-param? make-plan-param
 plan-param-index plan-param-key plan-param-slot)

(require racket/list
         "../../compiler/common/sexp.rkt")

;; storage plan

(define (storage-plan? x) (tagged-list? x 'storage-plan))
(define (make-storage-plan vregs slots params sret)
  (list 'storage-plan
        (list 'vregs vregs)
        (list 'slots slots)
        (list 'params params)
        (list 'sret sret)))
(define (storage-plan-vregs p) (tagged-field p 'vregs))
(define (storage-plan-slots p) (tagged-field p 'slots))
(define (storage-plan-params p) (tagged-field p 'params))
(define (storage-plan-sret p) (tagged-field p 'sret))

(define (storage-plan-module? x) (tagged-list? x 'storage-plan-module))
(define (make-storage-plan-module entries)
  (list 'storage-plan-module (list 'entries entries)))
(define (storage-plan-module-entries m) (tagged-field m 'entries))

(define (plan-vreg? x) (tagged-list? x 'plan-vreg))
(define (make-plan-vreg id key type kind name)
  (list 'plan-vreg id key type kind name))
(define (plan-vreg-id v) (list-ref v 1))
(define (plan-vreg-key v) (list-ref v 2))
(define (plan-vreg-type v) (list-ref v 3))
(define (plan-vreg-kind v) (list-ref v 4))
(define (plan-vreg-name v) (list-ref v 5))

(define (plan-slot? x) (tagged-list? x 'plan-slot))
(define (make-plan-slot id key kind type name)
  (list 'plan-slot id key kind type name))
(define (plan-slot-id s) (list-ref s 1))
(define (plan-slot-key s) (list-ref s 2))
(define (plan-slot-kind s) (list-ref s 3))
(define (plan-slot-type s) (list-ref s 4))
(define (plan-slot-name s) (list-ref s 5))

(define (plan-param? x) (tagged-list? x 'plan-param))
(define (make-plan-param index key slot) (list 'plan-param index key slot))
(define (plan-param-index p) (list-ref p 1))
(define (plan-param-key p) (list-ref p 2))
(define (plan-param-slot p) (list-ref p 3))
