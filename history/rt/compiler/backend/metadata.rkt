#lang racket/base

;; rt module metadata: call descriptors for function-pointer calls.

(provide rt-call-desc-items)

(require racket/list
         "../core/ir.rkt"
         "../core/frame.rkt"
         "../core/asm.rkt"
         "../core/asm-upstream.rkt")

(define (rt-call-desc-items module frame-map _options)
  (append*
   (for/list ([f (in-list (core-module-funs module))])
     (define label (core-fun-label f))
     (define layout (frame-map-layout frame-map label))
     (unless layout
       (raise-arguments-error 'rt-metadata
                              "missing frame layout for function"
                              "label" label))
     (define param-offsets (map cadr (frame-layout-params layout)))
     (define desc-label (call-desc-label label))
     (append
      (list (list 'align 8)
            (asm-label desc-label)
            (list 'value 8
                  (list '- (asm-label-chain label)
                        (asm-label-chain desc-label)))
            (list 'value 8 (frame-layout-size layout)))
      (for/list ([off (in-list param-offsets)])
        (list 'value 8 off))))))
