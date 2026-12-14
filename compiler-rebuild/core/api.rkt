#lang racket/base

;; Backend facade.  Everything exported here is printable data or a pure
;; function over that data.  Modules are grouped by main-flow stage; the single
;; orchestrator is pipeline.rkt (`run-backend` / `run-module-backend`).

(provide (all-from-out "bitset.rkt")
         (all-from-out "types.rkt")
         (all-from-out "ir.rkt")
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
         (all-from-out "asm-analysis.rkt")
         (all-from-out "frame.rkt")
         (all-from-out "emit.rkt")
         (all-from-out "image.rkt")
         (all-from-out "boot.rkt")
         (all-from-out "backend-flow.rkt")
         (all-from-out "pipeline.rkt"))

(require "bitset.rkt"
         "types.rkt"
         "ir.rkt"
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
         "asm-analysis.rkt"
         "frame.rkt"
         "emit.rkt"
         "image.rkt"
         "boot.rkt"
         "backend-flow.rkt"
         "pipeline.rkt")
