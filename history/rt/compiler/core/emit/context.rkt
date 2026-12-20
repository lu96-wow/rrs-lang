#lang racket/base

;; Explicit emitter context and per-function state passed to profile handlers.
;;
;; No mutable globals and no boxed point state: handlers receive the context
;; and the current emit-state and return updated asm items + state.

(provide (struct-out emit-state)
         (struct-out emit-context)
         make-emit-state
         emit-context-fun
         emit-context-layout
         emit-context-globals
         emit-context-code-info
         emit-context-profile
         emit-context-options
         emit-context-metadata)

(struct emit-state
  (next-id current-point)
  #:transparent)

(define (make-emit-state)
  (emit-state 0 #f))

(struct emit-context
  (profile
   fun
   layout
   globals
   code-info
   options
   metadata)
  #:transparent)
