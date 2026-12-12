#lang racket/base

;; checked asm region -> 额外 machine 事件。
;;
;; 这一层只把 asm 约束翻译成 use/def/clobber 事件；不做 liveness、不分配颜色。
;; linearize 只消费 mevent 纯数据，因此 liveness 不依赖 asm-region。

(provide asm-extra-events
         asm-vreg-map)

(require racket/list
         "../common/api.rkt"
         "../core/api.rkt"
         "../liveness/machine-view.rkt"
         "region-model.rkt")

(define (asm-vreg-map cr)
  (for/hash ([b (in-list (ar-checked-region-binds cr))])
    (values (ar-bind-name b)
            (asm-vreg (ar-checked-region-id cr) (ar-bind-name b)))))

(define (asm-vreg-set xs vregs)
  (for/list ([x (in-list xs)] #:when (hash-has-key? vregs x))
    (hash-ref vregs x)))

(define (asm-instr-clobbers ai vregs)
  (for/fold ([h (make-hash)])
            ([x (in-list (ar-instr-writes ai))]
             #:unless (hash-has-key? vregs x))
    (hash-set! h (canonical-preg x) #t)
    h))

(define (asm-extra-events i cr)
  (define vregs (asm-vreg-map cr))
  ;; in/inout 和 fixed vreg 在 region 入口被定义。显式给它们在入口一个
  ;; def，避免 machine liveness 把它们向前传播到整个基本块。
  (define entry-live
    (remove-duplicates
     (append
      (for/list ([b (in-list (ar-checked-region-binds cr))]
                 #:when (memq (ar-bind-mode b) '(in inout)))
        (hash-ref vregs (ar-bind-name b)))
      (for/list ([f (in-list (ar-checked-region-fixed cr))])
        (hash-ref vregs (ar-fixed-name f))))))
  (define start
    (if (null? entry-live)
        '()
        (list (mevent 'asm-start #f '() entry-live (make-hash) (i-asm-src i)))))
  (define body
    (for/list ([ai (in-list (ar-checked-region-instrs cr))])
      (mevent 'asm-sub ai
              (asm-vreg-set (ar-instr-reads ai) vregs)
              (asm-vreg-set (ar-instr-writes ai) vregs)
              (asm-instr-clobbers ai vregs)
              (ar-instr-src ai))))
  ;; fixed / out / inout 默认活到 region 末尾。
  (define end-live
    (remove-duplicates
     (for/list ([name (in-list (ar-checked-region-end-live cr))]
                #:when (hash-has-key? vregs name))
       (hash-ref vregs name))))
  (define end
    (if (null? end-live)
        '()
        (list (mevent 'asm-end #f end-live '() (make-hash) (i-asm-src i)))))
  (append start body end))
