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
  (define-fun main () void
    (define-var (Pair p))
    (let (((s64 i) 0))
      (while (< i 3)
        (set! i (add i 1)))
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
  (for ([s (in-list (frame-layout-slots l))])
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
     (define-fun f ((ptr p) (b64 i)) void
       (set! (field-ref p P a) (sext s64 (truncate s32 i)))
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
     (define-fun f ((ptr p) (ptr q)) void
       (store b64 p 0 (load b64 q 8))
       (return)))")]
        [is (bir-code-instrs (car (bir-module-codes b)))])
   (and (ormap i-load? is) (ormap i-store? is))))

;; frame-layout.slots 含全部槽；slot-map 只含带 key 的局部/参数。
;; 多次调用同一函数的 value 结果临时槽不能互相覆盖。
(let* ([b (lower-src "(module m rt
     (define-fun g ((val x)) val (return x))
     (define-fun f ((val a)) val
       (return (g (g (g a))))))")]
       [f (findf (lambda (c) (eq? (key-name (bir-code-sym c)) 'f))
                 (bir-module-codes b))]
       [l (bir-code-layout f)]
       [slots (frame-layout-slots l)]
       [value-slots (filter (lambda (s) (eq? (slot-region s) 'value)) slots)]
       [value-keyed
        (filter (lambda (s) (eq? (slot-region s) 'value))
                (hash-values (frame-layout-slot-map l)))])
  (check-equal? (length value-slots) (frame-layout-val-n l))
  (check-true (> (length value-slots) (length value-keyed)))
  (for ([(k s) (in-hash (frame-layout-slot-map l))])
    (check-true (not (eq? (slot-key/type s) #f)))))

;; asm 表达式结果取第一个 out/inout，与 typecheck 一致。
(let* ([b (lower-src "(module m rt
     (define-fun f ((s64 a) (s64 b)) s64
       (return
         (asm (bind ((inout a x) (out b y)))
              (effects)
              (li x 10)
              (li y 20)))))")]
       [f (car (bir-module-codes b))]
       [is (bir-code-instrs f)]
       [asm-index (index-of is (findf i-asm? is))]
       [asm (list-ref is asm-index)]
       [first-out (car (i-asm-bind asm))]
       [next-mov (findf i-mov? (drop is (add1 asm-index)))])
  (check-equal? (cadr first-out) 'inout)
  (check-equal? (i-mov-src next-mov) (caddr first-out)))

;; 不可达的 join 块不进入 BIR。
(let* ([b (lower-src "(module m rt
     (define-fun f ((bool c)) s64
       (begin
         (if c (return 1) (return 2))
         (return 3))))")]
       [f (car (bir-module-codes b))])
  (check-equal? (length (bir-code-blocks f)) 3))

;; 声明前写：set! 先于 define-var 时为局部槽按需分配
(check-not-false
 (lower-src "(module m rt
   (define-fun f () s64
     (begin
       (set! x 1)
       (define-var (s64 x) 2)
       (return x)))
   (define-fun main () void (return)))"))

;; let initializer 写后面的 let 绑定：槽按需分配
(check-not-false
 (lower-src "(module m rt
   (define-fun f () s64
     (let (((s64 a) (begin (set! b 1) 2))
           ((s64 b) 2))
       (return b)))
   (define-fun main () void (return)))"))

;; lambda-ptr：全局 init 是 code-desc 地址；调用/尾调用落到 BIR 间接指令
(define lp-b
  (lower-src "(module m rt
    (define-fun add ((s64 a) (s64 b)) s64 (return (+ a b)))
    (define-var ((lambda-ptr (s64 s64) s64) op) (lambda-ptr add))
    (define-fun call ((s64 a) (s64 b)) s64
      (define-var ((lambda-ptr (s64 s64) s64) f) (lambda-ptr add))
      (let (((s64 r) (lambda-ptr-call f a b)))
        (return r)))
    (define-fun tail ((s64 a) (s64 b)) s64
      (return (lambda-ptr-call op a b)))
    (define-fun main () void (return)))"))
(define lp-call (findf (lambda (c) (eq? (key-name (bir-code-sym c)) 'call))
                       (bir-module-codes lp-b)))
(define lp-tail (findf (lambda (c) (eq? (key-name (bir-code-sym c)) 'tail))
                       (bir-module-codes lp-b)))
(check-true (ormap i-call-ptr? (bir-code-instrs lp-call)))
(check-true (ormap i-tailcall-ptr? (bir-code-instrs lp-tail)))
(check-equal? (bir-global-init (car (bir-module-globals lp-b))) '(m add desc))
(check-true (ormap (lambda (i) (and (i-const? i)
                                    (pair? (i-const-op i))
                                    (eq? (car (i-const-op i)) 'lambda-desc)))
                   (bir-code-instrs lp-call)))

;; ---------------------------------------------------------------------------
;; 整数属性 -> BIR codegen 骨架（0015）

(define (first-code-instrs src)
  (bir-code-instrs (car (bir-module-codes (lower-src src)))))

(define (first-binop-op src)
  (i-binop-op (findf i-binop? (first-code-instrs src))))

(define (first-cmp-cc src)
  (i-cmp-cc (findf i-cmp? (first-code-instrs src))))

;; 窄整数算术插入 i-norm
(check-true (ormap i-norm? (first-code-instrs
  "(module m rt
     (define-fun f ((b8 a) (b8 b)) b8 (return (+ a b))))")))

;; rt 不插入除零/INT_MIN/-1 运行时检查（0016）：/ 只产生 binop，不产生 i-trap
(check-false (ormap i-trap? (first-code-instrs
  "(module m rt
     (define-fun f ((s64 a) (s64 b)) s64 (return (/ a b))))")))
(check-false (ormap i-trap? (first-code-instrs
  "(module m rt
     (define-fun f ((s64 a) (s64 b)) s64 (return (rem a b))))")))

;; unsigned / signed 除法
(check-equal? (first-binop-op
  "(module m rt
     (define-fun f ((b64 a) (b64 b)) b64 (return (/ a b))))")
              'divu)
(check-equal? (first-binop-op
  "(module m rt
     (define-fun f ((s64 a) (s64 b)) s64 (return (/ a b))))")
              'div)
(check-equal? (first-binop-op
  "(module m rt
     (define-fun f ((b32 a) (b32 b)) b32 (return (rem a b))))")
              'remu)

;; unsigned / signed 比较
(check-equal? (first-cmp-cc
  "(module m rt
     (define-fun f ((b64 a) (b64 b)) bool (return (< a b))))")
              'ltu)
(check-equal? (first-cmp-cc
  "(module m rt
     (define-fun f ((s64 a) (s64 b)) bool (return (< a b))))")
              'lt)

;; 指针比较按无符号地址序
(check-equal? (first-cmp-cc
  "(module m rt
     (define-fun f ((ptr a) (ptr b)) bool (return (< a b))))")
              'ltu)

;; bitcast 换符号后要按目标属性规范化
(check-true (ormap i-norm? (first-code-instrs
  "(module m rt
     (define-fun f ((b8 x)) s8 (return (bitcast s8 x))))")))


(printf "lower-test: ok\n")
