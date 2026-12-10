#lang racket/base

;; 链接脚本整数表达式（11 §3.4）
;;
;; 只有整数、符号地址/结束/大小/对齐查询、四则与对齐运算。
;; 不做前向引用：env 里查不到就是错误。
;;
;; env : 布局符号名 -> #(addr end size align)

(provide eval-mexpr
         (struct-out mexpr-error)
         (struct-out mexpr-value))

(require racket/match)

(struct mexpr-error exn:fail (form) #:transparent)

;; mexpr 环境值：布局符号的 addr/end/size/align。
;; end/size 在开放 region 收尾前可能是 #f；此时查询会报 mexpr-error。
(struct mexpr-value (addr end size align) #:transparent)

(define (eval-mexpr env e)
  (define (bad) (raise (mexpr-error (format "bad mexpr: ~a" e) (current-continuation-marks) e)))
  (cond
    [(exact-integer? e) e]
    [(symbol? e) (env-field env e 'addr)]
    [(pair? e)
     (match e
       [(list 'addr s) (env-field env s 'addr)]
       [(list 'end s) (env-field env s 'end)]
       [(list 'size s) (env-field env s 'size)]
       [(list 'align s) (env-field env s 'align)]
       [(cons '+ xs) (apply + (map (lambda (x) (eval-mexpr env x)) xs))]
       [(cons '- xs) (match (map (lambda (x) (eval-mexpr env x)) xs)
                       [(list x) (- x)]
                       [(list x y) (- x y)]
                       [(list x y z ...) (apply - x y z)])]
       [(list '* x y) (* (eval-mexpr env x) (eval-mexpr env y))]
       [(list 'div x y) (quotient (eval-mexpr env x) (eval-mexpr env y))]
       [(list 'mod x y) (modulo (eval-mexpr env x) (eval-mexpr env y))]
       [(list 'align-up x a) (let ([x (eval-mexpr env x)] [a (eval-mexpr env a)])
                               (* a (quotient (+ x (sub1 a)) a)))]
       [(list 'align-down x a) (let ([x (eval-mexpr env x)] [a (eval-mexpr env a)])
                                 (* a (quotient x a)))]
       [(cons 'min xs) (apply min (map (lambda (x) (eval-mexpr env x)) xs))]
       [(cons 'max xs) (apply max (map (lambda (x) (eval-mexpr env x)) xs))]
       [_ (bad)])]
    [else (bad)]))

(define (env-field env name field)
  (define v (hash-ref env name #f))
  (unless v
    (raise (mexpr-error (format "unknown layout symbol in mexpr: ~a" name)
                        (current-continuation-marks) name)))
  (define value
    (case field
      [(addr) (mexpr-value-addr v)]
      [(end) (mexpr-value-end v)]
      [(size) (mexpr-value-size v)]
      [(align) (mexpr-value-align v)]))
  (if (eq? value #f)
      (raise (mexpr-error (format "layout symbol ~a has no ~a yet" name field)
                          (current-continuation-marks) name))
      value))
