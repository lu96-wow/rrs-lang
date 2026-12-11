#lang racket/base

;; IntVar：字面量整数的类型变量，由上下文统一，未约束时默认 s64（07 §2.2）。
;;
;; 这里只放表示与收口；unify/默认化的策略在 typecheck/engine。

(provide (struct-out ivar)
         fresh-ivar
         ivar-resolved
         ivar-set!)

(struct ivar (id box) #:transparent)

(define ivar-counter 0)

(define (fresh-ivar)
  (begin0 (ivar ivar-counter (box #f))
          (set! ivar-counter (add1 ivar-counter))))

(define (ivar-resolved t)
  (let loop ([t t])
    (if (and (ivar? t) (unbox (ivar-box t))) (loop (unbox (ivar-box t))) t)))

(define (ivar-set! v t) (set-box! (ivar-box v) t))
