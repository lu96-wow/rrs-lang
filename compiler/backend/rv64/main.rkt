#lang racket/base

;; RV64 pre-register-allocation layout + relaxation layer.
;;
;; Backend pipeline contract:
;;   pre-RA asm items (fixed-size home-load/home-store + logical branches)
;;     -> layout.rkt / relax.rkt (before liveness + register allocation)
;;     -> pcode liveness/home allocation (scratch vregs are normal short-lived vregs)
;;     -> lower.rkt (home map + scratch coloring -> ordinary RV64 asm items)
;;     -> validate/check/encode
;;
;; No physical register is globally reserved for branch relaxation.

(require "frame.rkt"
         "ir.rkt"
         "layout.rkt"
         "relax.rkt"
         "convert.rkt"
         "allocate.rkt"
         "lower.rkt"
         "pipeline.rkt")

(provide (all-from-out "frame.rkt")
         (all-from-out "ir.rkt")
         (all-from-out "layout.rkt")
         (all-from-out "relax.rkt")
         (all-from-out "convert.rkt")
         (all-from-out "allocate.rkt")
         (all-from-out "lower.rkt")
         (all-from-out "pipeline.rkt"))
