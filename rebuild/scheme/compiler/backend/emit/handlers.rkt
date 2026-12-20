#lang racket/base

;; Scheme backend emit handlers for ABI-sensitive and scheme-specific ops.

(provide scheme-emit-call scheme-emit-tailcall scheme-emit-ret
         scheme-emit-safepoint scheme-emit-trap
         scheme-emit-alloc scheme-emit-state-get
         scheme-emit-app scheme-emit-app-list
         scheme-emit-tailcall-app scheme-emit-tailcall-app-list
         scheme-emit-boundary-call
         scheme-emit-snapshot-capture scheme-emit-resume-point
         scheme-emit-resume-continuation scheme-emit-abort-to-prompt)

(require "../../../../rt/compiler/core/emit/context.rkt"
         "../../../../rt/compiler/core/emit/memory.rkt"
         "../../../../rt/compiler/core/schema.rkt"
         "../../../../rt/compiler/core/ir.rkt"
         "../../../../rt/compiler/core/asm.rkt"
         "../../meta.rkt"
         "call.rkt"
         "scheme.rkt"
         "scheme-app.rkt"
         "boundary.rkt")

(define (boundary-abi-of ctx)
  (define p (assq 'boundary-exports (emit-context-options ctx)))
  (if p (or (cdr p) '()) '()))

(define (scheme-emit-call ctx instr state)
  (values
   (emit-call (emit-context-fun ctx)
              (emit-context-layout ctx)
              (emit-context-globals ctx)
              (emit-context-code-info ctx)
              instr)
   state))

(define (scheme-emit-tailcall ctx instr state)
  (define tid (emit-state-next-id state))
  (define-values (insns _tid)
    (emit-tailcall (emit-context-fun ctx)
                   (emit-context-layout ctx)
                   (emit-context-globals ctx)
                   (emit-context-code-info ctx)
                   instr tid))
  (values insns (emit-state (add1 tid) (emit-state-current-point state))))

(define (scheme-emit-ret ctx instr state)
  (values
   (emit-ret (emit-context-fun ctx)
             (emit-context-layout ctx)
             (instr-arg instr 0))
   state))

(define (scheme-emit-safepoint ctx instr state)
  (define point (instr-arg instr 0))
  (define fun (emit-context-fun ctx))
  (values
   (list (asm-label (qualify fun point)))
   (emit-state (emit-state-next-id state) point)))

(define (scheme-emit-trap ctx instr state)
  (values (list (asm-insn 'j (asm-sym scheme-trap-label))) state))

(define (scheme-emit-alloc ctx instr state)
  (define point (emit-state-current-point state))
  (unless point
    (errorf 'emit "scheme alloc in ~a has no preceding safepoint"
            (core-fun-label (emit-context-fun ctx))))
  (values
   (emit-alloc (emit-context-fun ctx)
               (emit-context-layout ctx)
               (emit-context-globals ctx)
               (emit-context-code-info ctx)
               (boundary-abi-of ctx)
               instr point)
   state))

(define (scheme-emit-state-get ctx instr state)
  (values
   (emit-state-get (instr-arg instr 0) (instr-arg instr 1)
                   (emit-context-layout ctx))
   state))

(define (scheme-emit-app ctx instr state)
  (define point (emit-state-current-point state))
  (unless point
    (errorf 'emit "scheme app in ~a has no preceding safepoint"
            (core-fun-label (emit-context-fun ctx))))
  (values
   (emit-app (emit-context-fun ctx)
             (emit-context-layout ctx)
             (emit-context-globals ctx)
             (emit-context-code-info ctx)
             (boundary-abi-of ctx)
             point instr)
   state))

(define (scheme-emit-app-list ctx instr state)
  (values
   (emit-app-list (emit-context-fun ctx)
                  (emit-context-layout ctx)
                  instr)
   state))

(define (scheme-emit-tailcall-app ctx instr state)
  (define point (emit-state-current-point state))
  (unless point
    (errorf 'emit "scheme tailcall-app in ~a has no preceding safepoint"
            (core-fun-label (emit-context-fun ctx))))
  (values
   (emit-tailcall-app (emit-context-fun ctx)
                      (emit-context-layout ctx)
                      (emit-context-globals ctx)
                      (emit-context-code-info ctx)
                      (boundary-abi-of ctx)
                      point instr)
   (emit-state (add1 (emit-state-next-id state)) point)))

(define (scheme-emit-tailcall-app-list ctx instr state)
  (values
   (emit-tailcall-app-list (emit-context-fun ctx)
                           (emit-context-layout ctx)
                           instr)
   (emit-state (add1 (emit-state-next-id state))
               (emit-state-current-point state))))

(define (scheme-emit-boundary-call ctx instr state)
  (values
   (emit-boundary-call (emit-context-fun ctx)
                       (emit-context-layout ctx)
                       (emit-context-globals ctx)
                       (emit-context-code-info ctx)
                       instr
                       (boundary-abi-of ctx))
   state))

(define (scheme-emit-snapshot-capture ctx instr state)
  (define tid (emit-state-next-id state))
  (values
   (emit-snapshot-capture (emit-context-fun ctx)
                          (emit-context-layout ctx)
                          instr tid)
   (emit-state (add1 tid) (emit-state-current-point state))))

(define (scheme-emit-resume-point ctx instr state)
  (values
   (emit-resume-point (emit-context-fun ctx)
                      (emit-context-layout ctx)
                      instr)
   state))

(define (scheme-emit-resume-continuation ctx instr state)
  (define tid (emit-state-next-id state))
  (values
   (emit-resume-continuation (emit-context-fun ctx)
                             (emit-context-layout ctx)
                             instr tid)
   (emit-state (add1 tid) (emit-state-current-point state))))

(define (scheme-emit-abort-to-prompt ctx instr state)
  (values
   (emit-abort-to-prompt (emit-context-fun ctx)
                         (emit-context-layout ctx)
                         instr)
   state))
