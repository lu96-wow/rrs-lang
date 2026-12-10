#lang racket/base

;; 绑定的身份与类型变量（12 §3、08 §3.1）
;;
;; `key`：局部绑定的身份（模块级用 module-symbol）。
;; `ivar`：IntVar —— 字面量整数的类型，由上下文统一，未约束时默认 s64（07 §2.2）。

(provide (struct-out key)
         make-key
         key<?
         (struct-out ivar)
         fresh-ivar
         ivar-resolved
         ivar-set!)

(struct key (name id) #:transparent
  #:property prop:custom-write
  (lambda (k port mode)
    (if (key? k) (fprintf port "~a.~a" (key-name k) (key-id k)) (display k port))))

(define key-counter 0)
(define (make-key name)
  (begin0 (key name key-counter) (set! key-counter (add1 key-counter))))
(define (key<? a b) (< (key-id a) (key-id b)))

(struct ivar (id box) #:transparent)
(define ivar-counter 0)
(define (fresh-ivar)
  (begin0 (ivar ivar-counter (box #f)) (set! ivar-counter (add1 ivar-counter))))
(define (ivar-resolved t)
  (let loop ([t t])
    (if (and (ivar? t) (unbox (ivar-box t))) (loop (unbox (ivar-box t))) t)))
(define (ivar-set! v t) (set-box! (ivar-box v) t))
