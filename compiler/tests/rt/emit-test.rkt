#lang racket/base

(require rackunit
         racket/list
         racket/port
         "../../driver/api.rkt")

(define (compile-src str)
  (compile-rt-source str))

(define src #<<SRC
(module hello rt
  (define-var (s64 g) 3)
  (define-fun add ((s64 x) (s64 y)) s64 (return (+ x y)))
  (define-fun main () unit
    (let (((s64 i) 0))
      (while (< i 3) (set! (s64 i) (add i 1)))
      (return))))
SRC
)

(define c (compile-src src))

;; 镜像：flat，从 code base 开始，覆盖到 bss base
(check-true (> (bytes-length (rt-compilation-image c)) 0))
(check-equal? (rt-compilation-entry c) #x80000000)
;; _start 的第一条是 `auipc t0, ...`（la-pcrel (d.arena)）
(check-equal? (bytes-ref (rt-compilation-image c) 0) #x97)

;; build 的段：text / data / bss
(define build (rt-compilation-build c))
(define segs (filter (lambda (x) (and (pair? x) (eq? (car x) 'segment))) (cdr build)))
(check-equal? (map (lambda (s) (cadr (assq 'name (cdr s)))) segs) '(text data bss))
(check-equal? (map (lambda (s) (cadr (assq 'kind (cdr s)))) segs) '(code data hole))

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
             (compile-src "(module m rt (define-fun main ((s64 x)) unit (return)))")))

(printf "emit-test: ok\n")
