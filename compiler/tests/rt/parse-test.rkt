#lang racket/base

(require rackunit
         racket/list
         "../../rt/parse.rkt"
         "../../rt/model.rkt"
         "../../syntax/reader.rkt"
         "../../common/syntax.rkt")

(define (parse-src str)
  (define forms (read-syntax-string str))
  (unless (= 1 (length forms)) (error 'parse-src "expected one form"))
  (parse-rt-program (stx->datum (car forms))))

(define prog #<<SRC
(module hello rt
  (struct Pair ((a s64) (b s64)))
  (struct Nested ((p Pair) (n s32)))
  (define-var (s64 counter) 0)
  (define-var ((array b8 16) buf))
  (define-fun add ((s64 x) (s64 y)) s64
    (return (+ x y)))
  (define (add2 (s64 x) (s64 y)) -> s64
    (return (add x y)))
  (define-fun main () void
    (let (((s64 i) 0))
      (while (< i 3)
        (set! counter (+ counter 1))
        (set! i (+ i 1)))
      (if (= counter 3)
          (return)
          (return)))))
SRC
)

(define m (parse-src prog))

(check-equal? (rt-module-path m) '(hello))
(check-equal? (length (rt-module-structs m)) 2)

;; struct 自动布局（07 §4.1）
(define pair (type-env-lookup (rt-module-types m) 'Pair))
(check-equal? (type->string pair) "(struct Pair)")
(check-equal? (type-size pair) 16)
(check-equal? (type-align pair) 8)
(check-equal? (map caddr (struct-fields pair)) '(0 8))

(define nested (type-env-lookup (rt-module-types m) 'Nested))
(check-equal? (map caddr (struct-fields nested)) '(0 16))
(check-equal? (type-size nested) 24)

;; array 类型：stride = align(sizeof, align)（07 §4.4）
(check-equal? (type-size (type-env-lookup (rt-module-types m) 'b8)) 1)

;; 全局变量
(define defs (rt-module-defs m))
(define counter (findf (lambda (d) (and (define-var-expr? d)
                                        (eq? (key-name (define-var-expr-key d)) 'counter)))
                       defs))
(check-true (define-var-expr? counter))
(check-equal? (define-var-expr-init counter) (literal-expr #f 0))
(check-equal? (type->string (define-var-expr-type counter)) "s64")

(define buf (findf (lambda (d) (and (define-var-expr? d)
                                    (eq? (key-name (define-var-expr-key d)) 'buf)))
                   defs))
(check-equal? (type->string (define-var-expr-type buf)) "(array b8 16)")

;; 函数
(define funs (filter define-fun-expr? defs))
(check-equal? (map (lambda (f) (key-name (define-fun-expr-key f))) funs) '(add add2 main))
(check-equal? (length (define-fun-expr-formals (car funs))) 2)

;; let 展开为 begin + define-var（07 §3.1）
(define main (caddr funs))
(define body (define-fun-expr-body main))
(check-true (begin-expr? body))
(define let-begin (car (begin-expr-exprs body)))
(check-true (begin-expr? let-begin))
(check-true (define-var-expr? (car (begin-expr-exprs let-begin))))
(check-equal? (length (begin-expr-exprs let-begin)) 3)  ; define-var, while, if

;; when 是核心形式；if 必须显式 else
(define when-m
  (parse-src "(module m rt (define-fun f ((bool c)) void (when c (return)) (return)))"))
(define when-fn (car (filter define-fun-expr? (rt-module-defs when-m))))
(define when-body (begin-expr-exprs (define-fun-expr-body when-fn)))
(check-true (when-expr? (car when-body)))
(check-equal? (length (when-expr-body (car when-body))) 1)

;; 错误：if 缺省 else
(check-exn exn:fail?
           (lambda () (parse-src "(module m rt (define-fun f ((bool c)) void (if c (return)) (return)))")))

;; 错误：when 至少要有一个 body
(check-exn exn:fail?
           (lambda () (parse-src "(module m rt (define-fun f ((bool c)) void (when c) (return)))")))

;; lambda-ptr：取值、调用、全局 init
(define lp-m
  (parse-src "(module m rt
    (define-fun add ((s64 a) (s64 b)) s64 (return (+ a b)))
    (define-var ((lambda-ptr (s64 s64) s64) op) (lambda-ptr add))
    (define-fun f () s64
      (return (lambda-ptr-call op 1 2))))"))
(define lp-op (findf (lambda (d) (and (define-var-expr? d)
                                      (eq? (key-name (define-var-expr-key d)) 'op)))
                     (rt-module-defs lp-m)))
(check-true (lambda-ptr-expr? (define-var-expr-init lp-op)))
(define lp-f (findf (lambda (d) (and (define-fun-expr? d)
                                     (eq? (key-name (define-fun-expr-key d)) 'f)))
                    (rt-module-defs lp-m)))
(define lp-ret (car (begin-expr-exprs (define-fun-expr-body lp-f))))
(check-true (return-expr? lp-ret))
(check-true (call-ptr-expr? (return-expr-value lp-ret)))

;; 错误：旧 (& x) 语法不再接受，改用 (get-addr x)
(check-exn exn:fail?
           (lambda ()
             (parse-src "(module m rt (define-fun f ((s64 x)) ptr (return (& x))))")))

;; 错误：旧 (set! (τ x) e) 语法不再接受
(check-exn exn:fail?
           (lambda ()
             (parse-src "(module m rt (define-fun f () void (set! (s64 x) 1) (return)))")))

;; 错误：任意二元列表不能当左值
(check-exn exn:fail?
           (lambda ()
             (parse-src "(module m rt (define-fun f () void (set! (foo x) 1) (return)))")))

;; 明确不做：rt 不接受 case-lambda / 多 arity 函数（changes/0013）
(check-exn exn:fail?
           (lambda ()
             (parse-src "(module m rt (define-fun f (case-lambda (((s64 x)) s64 (return x)))))")))

;; 错误：未绑定标识符
(check-exn exn:fail?
           (lambda () (parse-src "(module m rt (define-fun f () void (return nope)))")))

;; 错误：重复类型
(check-exn exn:fail?
           (lambda () (parse-src "(module m rt (struct A ()) (struct A ()))")))

;; layout-struct 显式布局校验（07 §4.1）
(check-true
 (type-struct?
  (type-env-lookup
   (rt-module-types
    (parse-src "(module m rt (layout-struct S (size 16) (align 8) ((a s64 0) (b s64 8))))"))
   'S)))

(check-exn exn:fail?
           (lambda ()
             (parse-src "(module m rt (layout-struct S (size 8) (align 8) ((a s64 0) (b s64 8))))")))

(printf "parse-test: ok\n")
