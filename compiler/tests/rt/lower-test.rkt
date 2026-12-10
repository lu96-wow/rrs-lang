#lang racket/base

(require rackunit
         racket/list
         "../../rt/api.rkt"
         "../../bir/api.rkt"
         "../../common/api.rkt"
         "../../syntax/api.rkt")

(define (lower-src str)
  (define m (parse-rt-program (stx->datum (car (read-syntax-string str)))))
  (lower-module (typecheck-module m)))

(define prog #<<SRC
(module m rt
  (struct Pair ((a s64) (b ptr)))
  (define-var (s64 g) 7)
  (define-fun add ((s64 x) (s64 y)) s64
    (return (+ x y)))
  (define-fun main () unit
    (let (((s64 i) 0) ((Pair p) 0))
      (while (< i 3)
        (set! (s64 i) (add i 1)))
      (return))))
SRC
)

(define bir (lower-src prog))
(define codes (bir-module-codes bir))
(check-equal? (map (lambda (c) (key-name (bir-code-sym c))) codes) '(add main))

;; 每个 code 的帧布局：8 字节对齐、槽在帧内、参数槽有序
(for ([c (in-list codes)])
  (define l (bir-code-layout c))
  (check-equal? (modulo (frame-layout-size l) 8) 0)
  (check-true (>= (frame-layout-size l) 24))
  (for ([s (in-hash-values (frame-layout-slot-map l))])
    (check-true (<= (+ (slot-off s) (slot-size s)) (frame-layout-size l))))
  (for ([off (in-list (frame-layout-param-slots l))])
    (check-true (and (>= off 24) (< off (frame-layout-size l))))))

;; add：两个参数槽 + 返回值临时槽
(define add (car codes))
(check-equal? (length (bir-code-params add)) 2)
(check-true (>= (frame-layout-size (bir-code-layout add)) 40))

;; main：有 while 的 brz/jump、有 call、有 ret
(define main (cadr codes))
(define instrs (bir-code-instrs main))
(check-true (ormap i-brz? instrs))
(check-true (ormap i-jump? instrs))
(check-true (ormap i-call? instrs))
(check-true (i-ret? (last instrs)))
(check-true (pair? (bir-code-blocks main)))
(check-equal? (bir-code-entry main) 0)
(check-true (i-ret? (bir-block-term (last (bir-code-blocks main)))))

;; 全局变量：有 bir-global，label 是 (m g)
(check-equal? (map bir-global-label (bir-module-globals bir)) '((m g)))
(check-equal? (bir-global-init (car (bir-module-globals bir))) 7)

;; struct 局部变量占 raw 区，并且不是 8 字节槽
(define main-layout (bir-code-layout main))
(check-true (>= (frame-layout-raw-n main-layout) 3))  ; i, p(16B), 临时槽若干

;; set! 到字段/下标
(check-true
 (let* ([b (lower-src "(module m rt
     (struct P ((a s64)))
     (define-fun f ((ptr p) (b64 i)) unit
       (set! (field-ref p P a) (sext s64 i))
       (set! (index-ref p (array b32 4) i) 1)
       (return)))")]
        [is (bir-code-instrs (car (bir-module-codes b)))])
   (and (ormap i-store? is) (>= (length (filter i-store? is)) 2))))

;; val 槽进 value 区
(check-true
 (let* ([b (lower-src "(module m rt (define-fun f ((val v)) val (return v)))")]
        [l (bir-code-layout (car (bir-module-codes b)))])
   (and (= 1 (frame-layout-val-n l))
        (= 0 (frame-layout-ptr-n l))
        (= 0 (frame-layout-raw-n l)))))   ; 只有 value 区

;; 尾调用：return 中的直接 call 生成 i-tailcall
(check-true
 (let* ([b (lower-src "(module m rt
     (define-fun g ((s64 x)) s64 (return x))
     (define-fun f ((s64 x)) s64 (return (g x))))")]
        [f (findf (lambda (c) (eq? (key-name (bir-code-sym c)) 'f))
                  (bir-module-codes b))])
   (ormap i-tailcall? (bir-code-instrs f))))

;; load/store 直接映射为 i-load / i-store
(check-true
 (let* ([b (lower-src "(module m rt
     (define-fun f ((ptr p) (ptr q)) unit
       (store b64 p 0 (load b64 q 8))
       (return)))")]
        [is (bir-code-instrs (car (bir-module-codes b)))])
   (and (ormap i-load? is) (ormap i-store? is))))

(printf "lower-test: ok\n")
