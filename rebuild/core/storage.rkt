#lang racket/base

;; Per-function storage plans.

(provide (struct-out storage-plan)
         (struct-out plan-vreg)
         (struct-out plan-slot)
         (struct-out plan-param)
         make-storage-plan make-plan-vreg make-plan-slot make-plan-param)

(require "info/api.rkt"
         "types.rkt")

(struct storage-plan (vregs slots params sret) #:transparent)
(struct plan-vreg (id ref type kind name) #:transparent)
(struct plan-slot (id ref kind type name) #:transparent)
(struct plan-param (index ref slot-id) #:transparent)

(define (make-storage-plan vregs slots params sret)
  (storage-plan vregs slots params sret))
(define (make-plan-vreg id ref type kind name)
  (plan-vreg id ref type kind name))
(define (make-plan-slot id ref kind type name)
  (plan-slot id ref kind type name))
(define (make-plan-param index ref slot-id)
  (plan-param index ref slot-id))
