#lang racket/base

;; stage 表与前缀运行（14 §6 阶段 3）
;;
;; 定位：单 profile 的**前端产物查看器**，不是完整编译主流程。
;;   - 每个 stage = (name requires provides run doc)
;;   - run-flow 按名字选择到某一层，或从某层跑到某层
;;   - 每个 stage 是纯函数：context 进，context 出
;;   - requires/provides 是显式键契约，run-flow 会检查
;;
;; 完整 rt 编译（runtime 链接、layout、最终 emit）在 driver/program.rkt；
;; 因此 rt-stages 停在 lower，不提供会误导人的“单模块 emit”。

(provide (struct-out stage)
         stage?
         rt-stages
         scheme-stages
         run-flow
         (struct-out flow-error))

(require racket/list
         racket/format
         (only-in "../syntax/api.rkt" read-syntax-string expand-module stx->datum)
         (only-in "../scheme/api.rkt" parse-module static-expand make-static-env)
         (only-in "../rt/api.rkt" parse-rt-program typecheck-module)
         (only-in "../bir/api.rkt" lower-module verify-module))

(struct stage (name requires provides run doc) #:transparent)
(struct flow-error exn:fail (stage) #:transparent)

(define (get ctx k)
  (hash-ref ctx k (lambda () (error 'flow "missing context key ~a" k))))

;; ---------------------------------------------------------------------------
;; rt profile：前端到 BIR

(define rt-stages
  (list
   (stage 'read '(source) '(syntax form)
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
          (lambda (ctx) (hash-set ctx 'bir (verify-module (lower-module (get ctx 'checked)))))
          "core-expr → BIR + 槽/帧定稿（08 §4–§6）")))

;; ---------------------------------------------------------------------------
;; scheme profile：前端到 static（后端在阶段 6）

(define scheme-stages
  (list
   (stage 'read '(source) '(syntax)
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
          (lambda (ctx)
            (hash-set ctx 'optimized
                      (static-expand (get ctx 'core) (make-static-env (get ctx 'core)))))
          "静态展开与折叠（01 §9.4）")))

;; ---------------------------------------------------------------------------
;; 运行

(define (stage-names stages) (map stage-name stages))

(define (stage-index stages name)
  (or (for/first ([s (in-list stages)] [i (in-naturals)]
                  #:when (eq? (stage-name s) name))
        i)
      (error 'flow "unknown stage ~a (available: ~a)" name (stage-names stages))))

(define (check-keys! ctx keys stage phase)
  (for ([k (in-list keys)])
    (unless (hash-has-key? ctx k)
      (error 'flow "stage ~a is missing ~a key ~a"
             (stage-name stage) phase k))))

;; selector: stage 名 = 跑到该 stage 为止；或 (list from to)
(define (run-flow profile seeds selector)
  (define stages (case profile
                   [(rt) rt-stages]
                   [(scheme) scheme-stages]
                   [else (error 'flow "unknown profile ~a" profile)]))
  (define-values (from to)
    (cond
      [(symbol? selector) (values 0 (stage-index stages selector))]
      [(and (pair? selector) (= 2 (length selector)))
       (values (stage-index stages (car selector))
               (stage-index stages (cadr selector)))]
      [else (error 'flow "bad selector ~a" selector)]))
  (when (> from to)
    (error 'flow "bad selector ~a: from stage is after to stage" selector))
  (for/fold ([ctx seeds])
            ([s (in-list (drop (take stages (add1 to)) from))])
    (check-keys! ctx (stage-requires s) s 'required)
    (define ctx*
      (with-handlers ([exn:fail?
                       (lambda (e)
                         (raise (flow-error (format "stage ~a: ~a"
                                                    (stage-name s) (exn-message e))
                                            (current-continuation-marks)
                                            (stage-name s))))])
        ((stage-run s) ctx)))
    (check-keys! ctx* (stage-provides s) s 'produced)
    ctx*))
