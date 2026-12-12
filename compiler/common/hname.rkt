#lang racket/base

;; 通用卫生名身份（binding identity）。
;;
;; 源语法中的 symbol 只用于显示、导出名和链接协议；所有绑定敏感的比较与查表
;; 都应使用 hname。局部绑定的 id 是 key，模块级绑定可以放 module-symbol 或
;; label-chain，类型绑定放类型身份。`spelling` 保留原始 symbol，仅用于诊断。

(provide (struct-out hname)
         hname=?
         hname-display)

(struct hname (space id spelling)
  #:transparent
  #:constructor-name make-hname
  #:property prop:custom-write
  (lambda (h port mode)
    (if (hname? h)
        (fprintf port "#<hname:~a:~a:~a>"
                 (hname-space h) (hname-spelling h) (hname-id h))
        (display h port))))

(define (hname=? a b)
  (and (hname? a)
       (hname? b)
       (eq? (hname-space a) (hname-space b))
       (equal? (hname-id a) (hname-id b))))

(define (hname-display h [default "?"])
  (cond
    [(hname? h) (or (hname-spelling h) default)]
    [else default]))
