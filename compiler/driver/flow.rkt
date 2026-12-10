#lang racket/base

;; stage 表与前缀运行（14 §6 阶段 3）
;;
;; 目的：任何一层都能单独跑、单独看产物，而不是"只有 compile 一个黑盒"。
;;   阶段 = (name requires provides run doc)
;;   run-flow 按名字选择到某一层，或从某层跑到某层。
;;
;; 每个 stage 是纯函数：context 进，context 出；后续 stage 只读自己 requires 的键。

(provide (struct-out stage)
         stage?
         rt-stages
         scheme-stages
         run-flow
         flow-artifact
         (struct-out flow-error))

(require racket/list
         racket/match
         racket/format
         (only-in "../syntax/api.rkt" read-syntax-string expand-module stx->datum)
         (only-in "../scheme/api.rkt" parse-module static-expand make-static-env)
         (only-in "../rt/api.rkt" parse-rt-program typecheck-module)
         (only-in "../bir/api.rkt" lower-module)
         (only-in "../backend/api.rkt" emit-image default-image-params))

(struct stage (name requires provides run doc) #:transparent)
(struct flow-error exn:fail (stage) #:transparent)

(define (get ctx k)
  (hash-ref ctx k (lambda () (error 'flow "missing context key ~a" k))))

;; ---------------------------------------------------------------------------
;; rt profile

(define rt-stages
  (list
   (stage 'read '() '(source syntax)
          (lambda (ctx)
            (define src (get ctx 'source))
            (define forms (read-syntax-string src '<rt>))
            (unless (= 1 (length forms)) (error 'read "expected exactly one module form"))
            (hash-set (hash-set ctx 'syntax forms) 'form (stx->datum (car forms))))
          "text → syntax（01 §2）")
   (stage 'parse '(form) '(module)
          (lambda (ctx) (hash-set ctx 'module (parse-rt-program (get ctx 'form))))
          "syntax → rt-module（07 §3–§4、08 §2）")
   (stage 'typecheck '(module) '(checked)
          (lambda (ctx) (hash-set ctx 'checked (typecheck-module (get ctx 'module))))
          "类型检查与局部定值（08 §3）")
   (stage 'lower '(checked) '(bir)
          (lambda (ctx) (hash-set ctx 'bir (lower-module (get ctx 'checked))))
          "core-expr → BIR + 槽/帧定稿（08 §4–§6）")
   (stage 'emit '(bir) '(image entry build)
          (lambda (ctx)
            (define params (hash-ref ctx 'params default-image-params))
            (define entry (hash-ref ctx 'entry 'main))
            (define-values (image entry-addr build) (emit-image (get ctx 'bir) params entry))
            (hash-set (hash-set (hash-set ctx 'image image) 'entry-addr entry-addr) 'build build))
          "BIR → RV64 → 镜像（13 §4–§7）")))

;; ---------------------------------------------------------------------------
;; scheme profile（后端在阶段 6）

(define scheme-stages
  (list
   (stage 'read '() '(source syntax)
          (lambda (ctx)
            (define src (get ctx 'source))
            (hash-set ctx 'syntax (read-syntax-string src '<scheme>)))
          "text → syntax（01 §2）")
   (stage 'expand '(syntax) '(expanded)
          (lambda (ctx)
            (define forms (get ctx 'syntax))
            (unless (= 1 (length forms)) (error 'expand "expected exactly one module form"))
            (hash-set ctx 'expanded (expand-module (car forms))))
          "syntax → syntax（01 §5、§8）")
   (stage 'parse '(expanded) '(core)
          (lambda (ctx) (hash-set ctx 'core (parse-module (get ctx 'expanded))))
          "syntax → core-expr（scope 消失，01 §9）")
   (stage 'static '(core) '(optimized)
          (lambda (ctx) (hash-set ctx 'optimized (static-expand (get ctx 'core) (make-static-env (get ctx 'core)))))
          "静态展开与折叠（01 §9.4）")))

;; ---------------------------------------------------------------------------
;; 运行

(define (stage-names stages) (map stage-name stages))

(define (find-stage stages name)
  (or (findf (lambda (s) (eq? (stage-name s) name)) stages)
      (error 'flow "unknown stage ~a (available: ~a)" name (stage-names stages))))

(define (index-of-name stages name)
  (for/first ([s (in-list stages)] [i (in-naturals)] #:when (eq? (stage-name s) name)) i))

;; selector: stage 名 = 跑到该 stage 为止；或 (list from to)
(define (run-flow profile seeds selector)
  (define stages (case profile
                   [(rt) rt-stages]
                   [(scheme) scheme-stages]
                   [else (error 'flow "unknown profile ~a" profile)]))
  (define-values (from to)
    (cond
      [(symbol? selector) (values 0 (index-of-name stages selector))]
      [(and (pair? selector) (= 2 (length selector)))
       (values (index-of-name stages (car selector)) (index-of-name stages (cadr selector)))]
      [else (error 'flow "bad selector ~a" selector)]))
  (unless (and from to) (error 'flow "bad selector ~a" selector))
  (for/fold ([ctx (for/hash ([(k v) (in-hash seeds)]) (values k v))])
            ([s (in-list (drop (take stages (add1 to)) from))])
    (with-handlers ([exn:fail? (lambda (e)
                                 (raise (flow-error (format "~a (stage ~a): ~a"
                                                            (if (exn? e) "error" "error")
                                                            (stage-name s) (exn-message e))
                                                    (current-continuation-marks) (stage-name s))))])
      ((stage-run s) ctx))))

;; 某一阶段的产物键（给 CLI --emit 用）
(define (flow-artifact profile name)
  (define stages (case profile [(rt) rt-stages] [(scheme) scheme-stages] [else '()]))
  (stage-provides (find-stage stages name)))
