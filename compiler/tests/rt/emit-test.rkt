#lang racket/base

(require rackunit
         racket/list
         racket/port
         "../../driver/api.rkt")

(define (compile-src str)
  (compile-rt-source str))

(define src #<<SRC
(module hello rt
  (require rt)
  (bind-rt-entry boot)
  (define (s64 g) 3)
  (define (add (s64 x) (s64 y)) s64 (return (+ x y)))
  (define (main) void
    (let (((s64 i) 0))
      (while (< i 3) (set! i (add i 1)))
      (return)))
  (define (boot) void
    (main)
    (when #t (exit #x10000000))
    (return)))

(module boot-map layout
  (region text   (base #x80000000) (size #x10000) (align 16) (flags r x))
  (region rodata (after text)      (size #x1000)  (align 16) (flags r))
  (region data   (after rodata)    (size #x20000) (align 16) (flags r w))
  (region bss    (after data)      (size #x10000) (align 16) (flags r w))
  (place rt.boot text text)
  (entry (rt.boot start)))
SRC
)

(define c (compile-src src))

;; 镜像：flat，从 code base 开始，覆盖到 bss base
(check-true (> (bytes-length (rt-compilation-image c)) 0))
(check-equal? (rt-compilation-entry c) #x80000000)
;; 新 boot：入口 rt.boot 在 text 基址，首条指令非零
(check-true (not (zero? (bytes-ref (rt-compilation-image c) 0))))

;; build 的段：text / data / bss
(define build (rt-compilation-build c))
(define segs (filter (lambda (x) (and (pair? x) (eq? (car x) 'segment))) (cdr build)))
(check-true (and (member 'text (map (lambda (s) (cadr (assq 'name (cdr s)))) segs)) #t))
(check-true (and (member 'data (map (lambda (s) (cadr (assq 'name (cdr s)))) segs)) #t))

;; code-desc 有 entry（等于符号地址）；link 表里有函数
(define link (findf (lambda (x) (and (pair? x) (eq? (car x) 'link))) (cdr build)))
(define symbols (map cadr (filter (lambda (e) (and (pair? e) (eq? (car e) 'symbol))) (cdr link))))
(check-not-false (and link (member '(hello add) symbols)))
(check-not-false (and link (member '(hello main) symbols)))
(check-not-false (and link (member '(hello g) symbols)))

;; 确定性：同一源码再编译一次，镜像与链接符号表逐字节/逐项相同（E2）。
;; 一次 c2 同时覆盖两个断言，避免重复编译。
(define c2 (compile-src src))
(define (link-symbols c)
  (define b (rt-compilation-build c))
  (define l (findf (lambda (x) (and (pair? x) (eq? (car x) 'link))) (cdr b)))
  (map cadr (filter (lambda (e) (and (pair? e) (eq? (car e) 'symbol))) (cdr l))))
(check-equal? (rt-compilation-image c) (rt-compilation-image c2))
(check-equal? (link-symbols c) (link-symbols c2))

;; 错误：入口函数没有参数之外的限制
(check-exn exn:fail?
           (lambda ()
             (compile-src "(module m rt (define-fun main ((s64 x)) void (return)))")))

(printf "emit-test: ok\n")
