#lang racket/base

;; rt backend convenience facade.
;;
;; Re-exports the neutral core API and binds engine operations to `rt-profile`.
;; rt frontend/driver/tests and (later) consumer-world tools can use these wrappers
;; without touching the generic engine signatures.

(provide (all-from-out "../core/api.rkt")
         (all-from-out "profile.rkt")
         ;; profile-dependent convenience wrappers
         verify-core verify-final verify-core! known-op?
         eliminate-dead-pure remove-dead-pure
         liveness barrier-sites dead-pure-sites block-use-def
         fold-block-live live-before-at live-after-at live-before-after-vectors
         verify-live-info
         compute-weights interference build-interference-adj interference-cost
         spill-slots build-spill-plan verify-spill-plan
         materialize-fun materialize-fallback-fun
         frame-fun frame-module
         emit-fun emit-module emit-module-metadata emit-module-data
         run-backend run-module-backend)

(require racket/list
         "../core/api.rkt"
         "../core/schema.rkt"
         "../core/verify.rkt"
         "../core/dce.rkt"
         "../core/liveness.rkt"
         "../core/weights.rkt"
         "../core/interference.rkt"
         "../core/spill.rkt"
         "../core/spill-plan.rkt"
         "../core/materialize.rkt"
         "../core/frame.rkt"
         "../core/emit.rkt"
         "../core/pipeline.rkt"
         "profile.rkt")

(define (verify-core module) (verify-core/profile rt-profile module))
(define (verify-final fun) (verify-final/profile rt-profile fun))
(define (verify-core! module) (verify-core!/profile rt-profile module))
(define (known-op? op) (known-op?/profile rt-profile op))

(define (eliminate-dead-pure fun) (eliminate-dead-pure/profile rt-profile fun))
(define (remove-dead-pure fun cfg live)
  (remove-dead-pure/profile rt-profile fun cfg live))

(define (liveness fun cfg) (liveness/profile rt-profile fun cfg))
(define (barrier-sites fun cfg info) (barrier-sites/profile rt-profile fun cfg info))
(define (dead-pure-sites fun cfg info) (dead-pure-sites/profile rt-profile fun cfg info))
(define (block-use-def fun n b) (block-use-def/profile rt-profile fun n b))
(define (fold-block-live fun cfg info b seed proc)
  (fold-block-live/profile rt-profile fun cfg info b seed proc))
(define (live-before-at fun cfg info pos)
  (live-before-at/profile rt-profile fun cfg info pos))
(define (live-after-at fun cfg info pos)
  (live-after-at/profile rt-profile fun cfg info pos))
(define (live-before-after-vectors fun cfg live)
  (live-before-after-vectors/profile rt-profile fun cfg live))
(define (verify-live-info fun cfg info)
  (verify-live-info/profile rt-profile fun cfg info))
(define (compute-weights fun cfg live)
  (compute-weights/profile rt-profile fun cfg live))
(define (interference fun cfg live weights)
  (interference/profile rt-profile fun cfg live weights))
(define (build-interference-adj fun cfg live [exclude #f])
  (build-interference-adj/profile rt-profile fun cfg live exclude))
(define (interference-cost fun cfg live)
  (interference-cost/profile rt-profile fun cfg live))

(define (spill-slots fun cfg allocation live moves)
  (spill-slots/profile rt-profile fun cfg allocation live moves))
(define (build-spill-plan fun cfg live allocation spill-map weights)
  (build-spill-plan/profile rt-profile fun cfg live allocation spill-map weights))
(define (verify-spill-plan fun cfg live allocation spill-map plan)
  (verify-spill-plan/profile rt-profile fun cfg live allocation spill-map plan))

(define (materialize-fun fun cfg live allocation spill-map plan)
  (materialize-fun/profile rt-profile fun cfg live allocation spill-map plan))
(define (materialize-fallback-fun fun cfg live allocation spill-map)
  (materialize-fallback-fun/profile rt-profile fun cfg live allocation spill-map))

(define (frame-fun fun) (frame-fun/profile rt-profile fun))
(define (frame-module module) (frame-module/profile rt-profile module))

(define (emit-fun fun layout globals code-info [options '()] [metadata '()])
  (emit-fun/profile rt-profile fun layout globals code-info
                    #:options options #:metadata metadata))
(define (emit-module module frame-map [options '()])
  (emit-module/profile rt-profile module frame-map #:options options))
(define (emit-module-metadata module [frame-map #f] [options '()])
  (if (not frame-map)
      '()
      (emit-module-metadata/profile rt-profile module frame-map #:options options)))
(define (emit-module-data module [frame-map #f] [options '()])
  (if (not frame-map)
      (emit-module-globals module)
      (emit-module-data/profile rt-profile module frame-map #:options options)))

(define (run-backend fun) (run-backend/profile rt-profile fun))
(define (run-module-backend module)
  (run-module-backend/profile rt-profile module))
