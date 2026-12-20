#lang racket/base

;; Scheme boundary emitter facade.
;;
;; Boundary-state machine emission lives in
;; `scheme/state/compiler/boundary-state.rkt`.

(provide (all-from-out "../../../state/compiler/boundary-state.rkt"))

(require "../../../state/compiler/boundary-state.rkt")
