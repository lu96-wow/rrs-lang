#lang racket/base

;; 局部绑定的身份（12 §3）。
;;
;; 模块级身份是 types/module-symbol.rkt 的 module-symbol；key 只用于局部绑定。

(provide (struct-out key)
         make-key
         key<?)

(struct key (name id) #:transparent
  #:property prop:custom-write
  (lambda (k port mode)
    (if (key? k) (fprintf port "~a.~a" (key-name k) (key-id k)) (display k port))))

(define key-counter 0)

(define (make-key name)
  (begin0 (key name key-counter) (set! key-counter (add1 key-counter))))

(define (key<? a b) (< (key-id a) (key-id b)))
