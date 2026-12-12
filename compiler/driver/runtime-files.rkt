#lang racket/base

;; Runtime source files added to every full-program compilation.
;;
;; The runtime is not a built-in/precompiled library: these files are ordinary
;; modules and go through the same reader / expander / module graph / parse /
;; typecheck / lower / backend pipeline as user modules.  This list only fixes
;; which source files the driver prepends, and in which order.
;;
;; Keep the order stable: rt.mem before rt (rt requires rt.mem), alloc and
;; boot are independent modules.

(provide runtime-source-files)

(require racket/runtime-path)

(define-runtime-path runtime-mem "../../runtime/rt/mem.rt")
(define-runtime-path runtime-object "../../runtime/rt/object.rt")
(define-runtime-path runtime-rt "../../runtime/rt/rt.rt")
(define-runtime-path runtime-alloc "../../runtime/alloc/alloc.rt")
(define-runtime-path runtime-boot "../../runtime/rt/boot.asm")

(define runtime-source-files
  (list runtime-mem runtime-object runtime-rt runtime-alloc runtime-boot))
