#lang racket/base

;; rt backend emit handlers for ABI-sensitive neutral ops.

(provide rt-emit-call
         rt-emit-tailcall
         rt-emit-ret
         rt-emit-call-ptr
         rt-emit-tailcall-ptr)

(require "../../core/emit/context.rkt"
         "../../core/schema.rkt"
         "../emit/call.rkt")

(define (rt-emit-call ctx instr state)
  (define insns
    (emit-call (emit-context-fun ctx)
               (emit-context-layout ctx)
               (emit-context-globals ctx)
               (emit-context-code-info ctx)
               instr))
  (values insns state))

(define (rt-emit-tailcall ctx instr state)
  (define tid (emit-state-next-id state))
  (define-values (insns _tid)
    (emit-tailcall (emit-context-fun ctx)
                   (emit-context-layout ctx)
                   (emit-context-globals ctx)
                   (emit-context-code-info ctx)
                   instr tid))
  (values insns (emit-state (add1 tid) (emit-state-current-point state))))

(define (rt-emit-ret ctx instr state)
  (values (emit-ret (emit-context-fun ctx)
                    (emit-context-layout ctx)
                    (instr-arg instr 0))
          state))

(define (rt-emit-call-ptr ctx instr state)
  (values (emit-call-ptr (emit-context-fun ctx)
                         (emit-context-layout ctx)
                         instr)
          state))

(define (rt-emit-tailcall-ptr ctx instr state)
  (define tid (emit-state-next-id state))
  (define-values (insns _tid)
    (emit-tailcall-ptr (emit-context-fun ctx)
                       (emit-context-layout ctx)
                       instr tid))
  (values insns (emit-state (add1 tid) (emit-state-current-point state))))
