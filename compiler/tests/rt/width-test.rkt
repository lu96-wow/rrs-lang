#lang racket/base

;; 自然宽度帧布局：slot 按声明类型占 size/align，BIR 值仍是 64 位规范值。

(require rackunit
         racket/list
         "../../rt/api.rkt"
         "../../bir/api.rkt"
         "../../common/api.rkt"
         "../../syntax/api.rkt")

(define (lower-src str)
  (define m (parse-rt-program (stx->datum (car (read-syntax-string str)))))
  (lower-module (typecheck-module m)))

(define (code-of b name)
  (findf (lambda (c) (eq? (key-name (bir-code-sym c)) name))
         (bir-module-codes b)))

(define (slot-of l name)
  (findf (lambda (s) (eq? (slot-name s) name))
         (frame-layout-slots l)))

;; 相邻 b8 参数：各自 1 字节，不重叠；frame-size 仍 16 对齐。
(let* ([b (lower-src "(module m rt
  (define-fun f ((b8 a) (b8 b)) s64
    (return (+ (zext s64 a) (zext s64 b)))))")]
       [l (bir-code-layout (code-of b 'f))]
       [a (slot-of l 'a)]
       [bb (slot-of l 'b)])
  (check-not-false a)
  (check-not-false bb)
  (check-equal? (slot-size a) 1)
  (check-equal? (slot-size bb) 1)
  (check-equal? (slot-type a) (int-type-by-name 'b8))
  (check-true (not (= (slot-off a) (slot-off bb))))
  (check-equal? (modulo (frame-layout-size l) 16) 0))

;; bool 1 字节；s64 8 字节且 8 对齐。
(let* ([b (lower-src "(module m rt
  (define-fun f () void
    (let (((bool t) #t) ((s64 n) 1))
      (return))))")]
       [l (bir-code-layout (code-of b 'f))]
       [t (slot-of l 't)]
       [n (slot-of l 'n)])
  (check-equal? (slot-size t) 1)
  (check-equal? (slot-size n) 8)
  (check-equal? (modulo (slot-off n) 8) 0))

;; 全局变量保留声明类型；data/bss 由 backend 按该类型编码。
(let* ([b (lower-src "(module m rt
  (define-var (b8 g) 65)
  (define-var (s64 h) 1)
  (define-fun f () void (return)))")]
       [gs (bir-module-globals b)]
       [g (findf (lambda (x) (eq? (last (bir-global-label x)) 'g)) gs)]
       [h (findf (lambda (x) (eq? (last (bir-global-label x)) 'h)) gs)])
  (check-equal? (bir-global-type g) (int-type-by-name 'b8))
  (check-equal? (bir-global-type h) (int-type-by-name 's64)))

;; 所有 raw 标量槽都进入 BIR 槽寄存器分配；窄槽的 home 保存 canonical 64 位值。
(let* ([b (lower-src "(module m rt
  (define-fun f ((b8 a)) s64
    (return (zext s64 a))))")]
       [b2 (assign-slot-registers b)]
       [f (code-of b2 'f)]
       [regs (bir-code-regs f)]
       [a (slot-of (bir-code-layout f) 'a)])
  (check-true (hash? regs))
  (check-true (hash-has-key? regs a))
  (check-equal? (slot-type a) (int-type-by-name 'b8)))

(printf "width-test: ok\n")
