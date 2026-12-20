#lang racket/base

;; Public compiler-side interface of scheme/state for scheme/compiler.
;;
;; Re-exports state layout/value constants, metadata helpers, lowering-state
;; mechanics, control/snapshot lowering, and boundary-state emission.  Nothing
;; in this module (or its dependencies) requires scheme/compiler modules.

(provide (all-from-out "layout.rkt"
                       "meta.rkt"
                       "gc-abi.rkt"
                       "gc-meta.rkt"
                       "lowering-state.rkt"
                       "runtime-helpers.rkt"
                       "roots-lower.rkt"
                       "control-lower.rkt"
                       "snapshot-lower.rkt"
                       "boundary-state.rkt"))

(require "layout.rkt"
         "meta.rkt"
         "gc-abi.rkt"
         "gc-meta.rkt"
         "lowering-state.rkt"
         "runtime-helpers.rkt"
         "roots-lower.rkt"
         "control-lower.rkt"
         "snapshot-lower.rkt"
         "boundary-state.rkt")
