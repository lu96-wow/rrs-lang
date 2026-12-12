#lang racket/base

;; typecheck/engine：与语言无关的类型检查核心。
;;
;; 只接受 types 的 type/check-core 与 ivar；不 require lang/rt/core-expr。
;; 提供 unify/join、ivar 收口、期望类型检查、literal 范围检查。
;; 语言消费者负责节点遍历与错误上下文。

(provide unify!
         join
         fresh-int
         default-ivars!
         expect-int!
         expect-check!
         expect-address!
         literal-fits?)

(require racket/list
         racket/match
         "../types/api.rkt")

(define (errorf fmt . args) (apply error 'typecheck fmt args))

(define (unify! a b what)
  (define ra (ivar-resolved a))
  (define rb (ivar-resolved b))
  (cond
    [(eq? ra rb) ra]
    [(type-never? ra) rb]
    [(type-never? rb) ra]
    [(type-void? ra)
     (if (type-void? rb)
         ra
         (errorf "~a: type mismatch ~a vs ~a" what (type->string ra) (type->string rb)))]
    [(type-void? rb)
     (errorf "~a: type mismatch ~a vs ~a" what (type->string ra) (type->string rb))]
    [(and (ivar? ra) (ivar? rb)) (ivar-set! ra rb) rb]
    [(ivar? ra)
     (unless (check-bnum? (type->check-core rb))
       (errorf "~a: integer literal cannot be used as ~a" what (type->string rb)))
     (ivar-set! ra rb) rb]
    [(ivar? rb)
     (unless (check-bnum? (type->check-core ra))
       (errorf "~a: integer literal cannot be used as ~a" what (type->string ra)))
     (ivar-set! rb ra) ra]
    ;; Type checking compares check cores, not front-end identities.  In
    ;; particular addr and b64 are different front-end types with the same core.
    [(check-core-equal? (type->check-core ra) (type->check-core rb)) ra]
    ;; Raw addr and typed (ptr S) are compatible at the storage boundary.
    ;; Typed pointers with different pointee types remain distinct.
    [(check-pointer-compatible? (type->check-core ra) (type->check-core rb))
     (if (check-ptr? (type->check-core ra)) ra rb)]
    [else (errorf "~a: type mismatch ~a vs ~a" what (type->string ra) (type->string rb))]))

(define (fresh-int ivars)
  (define v (fresh-ivar))
  (set-box! ivars (cons v (unbox ivars)))
  v)

(define (default-ivars! ivars)
  (for ([v (in-list (unbox ivars))])
    (define r (ivar-resolved v))
    (when (ivar? r) (ivar-set! r (int-type-by-name 's64)))))

;; 期望整数 core；ivar 允许保持未约束（由 default 收口到 s64）。
;; 返回前端类型，调用方不应把检查 core 写回表达式节点。
(define (expect-int! t what)
  (define r (ivar-resolved t))
  (cond
    [(ivar? r) r]
    [(check-bnum? (type->check-core r)) r]
    [else (errorf "~a: expects an integer, got ~a" what (type->string r))]))

;; pred : check-type -> boolean
(define (expect-check! t pred what)
  (define r (ivar-resolved t))
  (cond
    [(ivar? r) (errorf "~a: cannot infer type" what)]
    [(pred (type->check-core r)) r]
    [else (errorf "~a: unexpected type ~a" what (type->string r))]))

;; Address positions give an unconstrained integer literal the front-end `addr`
;; type.  This is what makes `(deref #x10000000 Uart)` work without a separate
;; integer-to-address conversion primitive.
(define (expect-address! t what)
  (define r (ivar-resolved t))
  (cond
    [(ivar? r)
     (ivar-set! r addr-type)
     addr-type]
    [(check-pointer-like? (type->check-core r)) r]
    [else (errorf "~a: unexpected type ~a" what (type->string r))]))

(define (join a b what)
  (define ra (ivar-resolved a))
  (define rb (ivar-resolved b))
  (cond
    [(type-never? ra) rb]
    [(type-never? rb) ra]
    [(or (ivar? ra) (ivar? rb)) (unify! ra rb what)]
    [(check-core-equal? (type->check-core ra) (type->check-core rb)) ra]
    [(check-pointer-compatible? (type->check-core ra) (type->check-core rb))
     (if (check-ptr? (type->check-core ra)) ra rb)]
    [(type-void? ra) (errorf "~a: cannot join ~a and ~a" what (type->string ra) (type->string rb))]
    [(type-void? rb) (errorf "~a: cannot join ~a and ~a" what (type->string ra) (type->string rb))]
    [else (errorf "~a: cannot join ~a and ~a" what (type->string ra) (type->string rb))]))

(define (literal-fits? v c)
  (define w (check-bnum-width c))
  (if (check-bnum-signed? c)
      (let ([half (expt 2 (sub1 w))])
        (and (>= v (- half)) (< v half)))
      (and (>= v 0) (< v (expt 2 w)))))

