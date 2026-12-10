#lang racket/base

;; 0011 §5.6/§10.8：vasm 校验 + liveness + 图着色。

(require rackunit
         racket/list
         racket/set
         "../../vasm/api.rkt"
         "../../backend/effects.rkt"
         "../../common/api.rkt")

(define (bind name mode key type) (list name mode key type))

(define (vb binds instrs)
  (validate-asm-block binds '() instrs
                      #:effects vasm-instr-effects
                      #:normalize-preg normalize-physical-register))

;; 后端接口：读写集
(let-values ([(r w) (vasm-instr-effects '(add t a b))])
  (check-equal? r '(a b))
  (check-equal? w '(t)))
(let-values ([(r w) (vasm-instr-effects '(load 8 d p i))])
  (check-equal? r '(p))
  (check-equal? w '(d)))
(let-values ([(r w) (vasm-instr-effects '(store 1 p i v))])
  (check-equal? r '(p v))
  (check-equal? w '()))
(let-values ([(r w) (vasm-instr-effects '(cmp eq d a b))])
  (check-equal? r '(a b))
  (check-equal? w '(d)))
(let-values ([(r w) (vasm-instr-effects '(li d 5000))])
  (check-equal? r '())
  (check-equal? w '(d)))

;; 合法块：a,b in，t out
(define v1
  (vb (list (bind 'a 'in 'ka 's64)
            (bind 'b 'in 'kb 's64)
            (bind 't 'out 'kt 's64))
      '((add t a b))))
(check-true (vblock? v1))

;; liveness：a,b,t 互相干涉
(define lv (block-liveness v1 #:normalize-preg normalize-physical-register))
(for ([a '(a b t)])
  (check-true (pair? (hash-keys (graph-neighbors (liveness-interference lv) a)))))
(check-equal? (hash-count (vblock-fixed v1)) 0)

;; 图着色：三者不同色
(define colors (allocate-block v1 #:normalize-preg normalize-physical-register))
(check-equal? (length (set->list (list->set (hash-values colors)))) 3)
(check-true (not (equal? (hash-ref colors 'a) (hash-ref colors 'b))))
(check-true (not (equal? (hash-ref colors 'a) (hash-ref colors 't))))
(check-true (not (equal? (hash-ref colors 'b) (hash-ref colors 't))))

;; fixed-reg 硬约束
(define v2
  (vb (list (bind 'a 'in 'ka 's64)
            (bind 'b 'in 'kb 's64)
            (bind 't 'out 'kt 's64))
      '((fixed-reg a s10)
        (add t a b))))
(define c2 (allocate-block v2 #:normalize-preg normalize-physical-register))
(check-equal? (hash-ref c2 'a) 'x26) ; s10 -> x26
(check-true (not (equal? (hash-ref c2 'b) 'x26)))
(check-true (not (equal? (hash-ref c2 't) 'x26)))
;; fixed-reg 不再是 vblock 里的伪指令，而是显式 vreg -> preg 状态。
(check-equal? (hash-ref (vblock-fixed v2) 'a) 'x26)
(check-false (ormap (lambda (i)
                      (define ins (vinstr-instr i))
                      (and (pair? ins) (eq? (car ins) 'fixed-reg)))
                    (vblock-instrs v2)))

;; 禁止控制流
(check-exn exn:fail? (lambda () (vb (list) '((j 0)))))
(check-exn exn:fail? (lambda () (vb (list) '((beq a b 0)))))

;; 读未定义 vreg
(check-exn exn:fail?
           (lambda ()
             (vb (list (bind 'a 'in 'ka 's64)
                       (bind 'b 'temp #f 's64)
                       (bind 't 'out 'kt 's64))
                 '((add t a b)))))

;; out 未写
(check-exn exn:fail?
           (lambda ()
             (vb (list (bind 'a 'in 'ka 's64)
                       (bind 't 'out 'kt 's64))
                 '((add a a a)))))

;; fixed-reg 冲突
(check-exn exn:fail?
           (lambda ()
             (vb (list (bind 'a 'in 'ka 's64)
                       (bind 'b 'in 'kb 's64))
                 '((fixed-reg a s10)
                   (fixed-reg b s10)))))

;; 寄存器不足
(check-exn exn:fail?
           (lambda ()
             (allocate-block v1 #:available '(x5)
                             #:normalize-preg normalize-physical-register)))

;; asm 不提供 la：地址用 rt 的 get-addr / layout-addr / layout-bind。
(check-exn exn:fail?
           (lambda () (vasm-instr-effects '(la t (m a)))))

(printf "vasm-test: ok\n")
