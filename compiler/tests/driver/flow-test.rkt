#lang racket/base

;; stage 表与前缀运行（14 §6 阶段 3）

(require rackunit
         racket/file
         racket/runtime-path
         "../../driver/api.rkt")

(define-runtime-path hello "../../../examples/rt/hello.rt")
(define hello-src (file->string hello))
;; run-flow 是单 module 前端口径；hello 现在带 layout/boot，用最小单 module 测 stage。
(define src "(module m rt (define-fun main () void (return)))")

;; 跑到 lower：有 bir，没有 image
(define ctx-lower (run-flow 'rt (hash 'source src) 'lower))
(check-true (hash-has-key? ctx-lower 'bir))
(check-false (hash-has-key? ctx-lower 'image))

;; stage 视图只用于看前端中间产物；完整流程（含 runtime/、layout）走 compile-rt-source
(define full (compile-rt-source hello-src))
(check-true (bytes? (rt-compilation-image full)))
(check-equal? (rt-compilation-entry full) #x80000000)
(check-true (pair? (rt-compilation-forms full)))

;; scheme 的 stage 表：跑到 static
(define scheme-src "(module m scheme (define (f x) (+ x 1)))")
(define ctx-scheme (run-flow 'scheme (hash 'source scheme-src) 'static))
(check-true (hash-has-key? ctx-scheme 'optimized))
;; 从中间开始：只跑 static（seed 里带 core）
(define ctx-static (run-flow 'scheme (hash 'core (hash-ref ctx-scheme 'core)) '(static static)))
(check-true (hash-has-key? ctx-static 'optimized))

;; 未知 stage
(check-exn exn:fail? (lambda () (run-flow 'rt (hash 'source src) 'nope)))
;; rt 前端 stage 不提供 emit；完整 emit 由 compile-rt-source / compile-rt-until 'emit 负责
(check-exn exn:fail? (lambda () (run-flow 'rt (hash 'source src) 'emit)))
;; requires 契约：stage 缺输入键直接报错
(check-exn exn:fail? (lambda () (run-flow 'rt (hash) 'parse)))

;; compile-rt-until：在 typecheck 停下时没有 image
(define c (compile-rt-until src 'typecheck))
(check-not-false (rt-compilation-checked c))
(check-false (rt-compilation-image c))
(check-exn exn:fail? (lambda () (write-image! c "/tmp/should-not-exist.bin")))

;; stage 名表
(check-equal? (map stage-name rt-stages) '(read parse typecheck lower))
(check-equal? (map stage-name scheme-stages) '(read expand parse static))

(printf "flow-test: ok\n")
