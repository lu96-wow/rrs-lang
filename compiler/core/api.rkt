#lang racket/base

;; Backend facade.  Passes export printable data and pure functions over it;
;; backend-flow.rkt declares the ordered stages and data keys over the shared
;; flow layer, and pipeline.rkt keeps the `run-backend` /
;; `run-module-backend` legacy result views.

(provide (all-from-out "bitset.rkt")
         (all-from-out "types.rkt")
         (all-from-out "ir.rkt")
         (all-from-out "scheme-layout.rkt")
         (all-from-out "schema.rkt")
         (all-from-out "cfg.rkt")
         (all-from-out "liveness.rkt")
         (all-from-out "dce.rkt")
         (all-from-out "weights.rkt")
         (all-from-out "interference.rkt")
         (all-from-out "allocate.rkt")
         (all-from-out "spill.rkt")
         (all-from-out "spill-plan.rkt")
         (all-from-out "materialize.rkt")
         (all-from-out "registers.rkt")
         (all-from-out "verify.rkt")
         (all-from-out "asm.rkt")
         (all-from-out "asm-upstream.rkt")
         (all-from-out "relax.rkt")
         (all-from-out "asm-analysis.rkt")
         (all-from-out "frame.rkt")
         (all-from-out "emit.rkt")
         (all-from-out "image.rkt")
         (all-from-out "world.rkt")
         (all-from-out "linker.rkt")
         (all-from-out "world-init.rkt")
         (all-from-out "boot.rkt")
         (all-from-out "scheme-live-map.rkt")
         (all-from-out "scheme-boot.rkt")
         (all-from-out "boundary.rkt")
         (all-from-out "backend-flow.rkt")
         (all-from-out "pipeline.rkt"))

(require "bitset.rkt"
         "types.rkt"
         "ir.rkt"
         "scheme-layout.rkt"
         "schema.rkt"
         "cfg.rkt"
         "liveness.rkt"
         "dce.rkt"
         "weights.rkt"
         "interference.rkt"
         "allocate.rkt"
         "spill.rkt"
         "spill-plan.rkt"
         "materialize.rkt"
         "registers.rkt"
         "verify.rkt"
         "asm.rkt"
         "asm-upstream.rkt"
         "relax.rkt"
         "asm-analysis.rkt"
         "frame.rkt"
         "emit.rkt"
         "image.rkt"
         "world.rkt"
         "linker.rkt"
         "world-init.rkt"
         "boot.rkt"
         "scheme-live-map.rkt"
         "scheme-boot.rkt"
         "boundary.rkt"
         "backend-flow.rkt"
         "pipeline.rkt")
