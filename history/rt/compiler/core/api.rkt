#lang racket/base

;; Generic backend engine API (profile-neutral).
;;
;; Engine functions that need instruction/profile rules take a `profile`
;; explicitly.  Language/world facades (e.g. `../backend/api.rkt`) bind them to
;; a concrete profile.

(provide (all-from-out "bitset.rkt")
         (all-from-out "types.rkt")
         (all-from-out "ir.rkt")
         (all-from-out "profile.rkt")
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
         (all-from-out "link-contract.rkt")
         (all-from-out "world.rkt")
         (all-from-out "linker.rkt")
         (all-from-out "image-plan.rkt")
         (all-from-out "boot.rkt")
         (all-from-out "backend-flow.rkt")
         (all-from-out "pipeline.rkt"))

(require "bitset.rkt"
         "types.rkt"
         "ir.rkt"
         "profile.rkt"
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
         "link-contract.rkt"
         "world.rkt"
         "linker.rkt"
         "image-plan.rkt"
         "boot.rkt"
         "backend-flow.rkt"
         "pipeline.rkt")
