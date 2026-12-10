#lang racket/base

;; rt 的编译编排（14 §3）：syntax → rt-module → BIR → 镜像。
;;
;; 具体顺序由 driver/flow.rkt 的 stage 表决定；这里只是把流程结果包成
;; `rt-compilation`，并提供 `#:until` 以便在任一层停下。

(provide (struct-out rt-compilation)
         compile-rt-source
         compile-rt-file
         compile-rt-form
         compile-rt-until
         write-image!
         default-image-params
         (struct-out image-params))

(require racket/list
         racket/port
         "../syntax/api.rkt"
         "flow.rkt"
         "program.rkt"
         "../backend/api.rkt")

(struct rt-compilation (source syntax module checked bir image entry build) #:transparent)

(define (context->compilation source form ctx)
  (rt-compilation source form
                  (hash-ref ctx 'module #f)
                  (hash-ref ctx 'checked #f)
                  (hash-ref ctx 'bir #f)
                  (hash-ref ctx 'image #f)
                  (hash-ref ctx 'entry-addr #f)
                  (hash-ref ctx 'build #f)))

;; until : 'read | 'parse | 'typecheck | 'lower | 'emit
(define (compile-rt-until text [until 'emit]
                          [source '<string>]
                          [params (default-image-params)]
                          [entry 'main])
  (cond
    ;; 完整流程走 compile-program（会链接 runtime/ 与 image-map）
    [(eq? until 'emit) (compile-rt-source text source params entry)]
    [else
     (define ctx (run-flow 'rt (hash 'source text 'params params 'entry entry) until))
     (context->compilation source (hash-ref ctx 'form #f) ctx)]))

(define (compile-rt-source text [source '<string>] [params (default-image-params)] [entry 'main])
  (define forms (read-syntax-string text source))
  (unless (pair? forms) (error 'compile-rt "empty input"))
  (define pc (compile-program (map stx->datum forms) entry params))
  (rt-compilation source (car (map stx->datum forms))
                  (and (pair? (program-compilation-checked pc))
                       (last (program-compilation-checked pc)))
                  (and (pair? (program-compilation-checked pc))
                       (last (program-compilation-checked pc)))
                  (program-compilation-bir pc)
                  (program-compilation-image pc)
                  (program-compilation-entry pc)
                  (program-compilation-build pc)))

(define (compile-rt-file path [params (default-image-params)] [entry 'main])
  (define p (if (path? path) path (string->path path)))
  (compile-rt-source (call-with-input-file p port->string)
                     (path->string p) params entry))

(define (compile-rt-form form [params (default-image-params)] [entry 'main])
  (define pc (compile-program (list form) entry params))
  (rt-compilation '<form> form
                  (last (program-compilation-checked pc))
                  (last (program-compilation-checked pc))
                  (program-compilation-bir pc)
                  (program-compilation-image pc)
                  (program-compilation-entry pc)
                  (program-compilation-build pc)))

(define (write-image! c path)
  (unless (rt-compilation-image c)
    (error 'write-image "this compilation stopped before the emit stage"))
  (call-with-output-file path #:exists 'replace
    (lambda (out) (write-bytes (rt-compilation-image c) out))))
