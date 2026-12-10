#lang racket/base

;; rt 的编译编排（14 §3）：syntax → rt-module → BIR → 镜像。
;;
;; 两种入口：
;;   compile-rt-source / compile-program：完整 rt 程序（runtime + layout + emit）
;;   compile-rt-until：前端产物查看器，停在任一层；emit 仍走完整流程
;;
;; `rt-compilation` 同时承载两种结果：
;;   - forms/form/syntax 来自 read；
;;   - module/checked/bir 是单模块前端阶段产物；
;;   - image/entry/build 只在真正 emit 后存在；
;;   - 完整多模块编译没有“单模块 module”，因此 module = #f；
;;     checked 保留最后一个模块，仅作 v1 查看便利。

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

(struct rt-compilation
  (source forms form module checked bir image entry build)
  #:transparent)

(define (context->compilation source ctx)
  (rt-compilation source
                  (hash-ref ctx 'syntax #f)
                  (hash-ref ctx 'form #f)
                  (hash-ref ctx 'module #f)
                  (hash-ref ctx 'checked #f)
                  (hash-ref ctx 'bir #f)
                  (hash-ref ctx 'image #f)
                  (hash-ref ctx 'entry-addr #f)
                  (hash-ref ctx 'build #f)))

;; until : 'read | 'parse | 'typecheck | 'lower | 'emit
;; 'emit 不是前端 stage：它走完整 compile-program（链接 runtime 与 layout）。
;; 前端 --emit 视图是单 module 口径；多 module 文件里选唯一的 rt module。
(define (single-rt-source text)
  (define forms (map stx->datum (read-syntax-string text '<emit>)))
  (define rt-forms
    (filter (lambda (f)
              (and (pair? f) (eq? (car f) 'module)
                   (>= (length f) 3) (eq? (caddr f) 'rt)))
            forms))
  (cond
    [(null? rt-forms) (error 'compile-rt "no rt module in input")]
    [(> (length rt-forms) 1)
     (error 'compile-rt "--emit supports one rt module per input (found ~a)"
            (length rt-forms))]
    [else (format "~s" (car rt-forms))]))

(define (compile-rt-until text [until 'emit]
                          [source '<string>]
                          [params (default-image-params)])
  (cond
    [(eq? until 'emit) (compile-rt-source text source params)]
    [else
     (define ctx (run-flow 'rt (hash 'source (single-rt-source text) 'params params) until))
     (context->compilation source ctx)]))

(define (compile-rt-source text [source '<string>] [params (default-image-params)])
  (define forms (read-syntax-string text source))
  (unless (pair? forms) (error 'compile-rt "empty input"))
  (define datums (map stx->datum forms))
  (define pc (compile-program datums params))
  (define checked (program-compilation-checked pc))
  (rt-compilation source
                  forms
                  (car datums)
                  #f
                  (and (pair? checked) (last checked))
                  (program-compilation-bir pc)
                  (program-compilation-image pc)
                  (program-compilation-entry pc)
                  (program-compilation-build pc)))

(define (compile-rt-file path [params (default-image-params)])
  (define p (if (path? path) path (string->path path)))
  (compile-rt-source (call-with-input-file p port->string)
                     (path->string p) params))

(define (compile-rt-form form [params (default-image-params)])
  (define pc (compile-program (list form) params))
  (define checked (program-compilation-checked pc))
  (rt-compilation '<form>
                  #f
                  form
                  #f
                  (and (pair? checked) (last checked))
                  (program-compilation-bir pc)
                  (program-compilation-image pc)
                  (program-compilation-entry pc)
                  (program-compilation-build pc)))

(define (write-image! c path)
  (unless (rt-compilation-image c)
    (error 'write-image "this compilation stopped before the emit stage"))
  (call-with-output-file path #:exists 'replace
    (lambda (out) (write-bytes (rt-compilation-image c) out))))
