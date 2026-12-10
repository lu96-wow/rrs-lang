#lang racket/base

;; 整程序编译（14 §6 阶段 4/4b/4c）
;;
;;   read forms
;;     -> modules/graph: 依赖图、拓扑序、恰好一个 image-map
;;     -> 每个 module（拓扑序）：装导入 -> parse -> typecheck -> 导出签名；收集 layout-bind
;;     -> bir/lower-program（pinned 变量只记符号名，不记地址）
;;     -> backend/collect-sections（按 module/kind 分组）
;;     -> backend/measure-sections（provisional 段；地址无关）
;;     -> imagemap/elaborate（size provider + 默认 placement + 开放 region）
;;     -> imagemap/link（layout-bind 链接侧）
;;     -> backend/emit（段 = region，section 按 image 顺序；bind-labels + encode）
;;     -> flat 镜像
;;
;; 关键不变量（13 §7）：**度量先于 link，编码晚于 link**（E8）。

(provide (struct-out program-compilation)
         compile-program
         compile-program-files
         read-program-files)

(require racket/list
         racket/port
         racket/runtime-path
         "../syntax/api.rkt"
         "../modules/api.rkt"
         "../imagemap/api.rkt"
         "../rt/api.rkt"
         "../bir/api.rkt"
         "../vasm/api.rkt"
         "../backend/api.rkt")

(struct program-compilation
  (graph checked bir sections sizes image-layout image entry build) #:transparent)

(define-runtime-path runtime-rt "../../runtime/rt/rt.rt")
(define-runtime-path runtime-mem "../../runtime/rt/mem.rt")
(define-runtime-path runtime-alloc "../../runtime/alloc/alloc.rt")

;; 运行时库作为普通 rt module 链接（阶段 5）。
;; runtime core 自动链接；用户仍要显式 (require rt) 才拿到 API。
(define (read-runtime-file path)
  (map stx->datum (call-with-input-file path read-syntax-port)))

(define (requires-path? forms path)
  (for/or ([form (in-list forms)])
    (for/or ([spec (in-list (module-form-require-specs form))])
      (memq path (require-spec-paths spec)))))

(define (link-runtime forms)
  ;; core runtime 总是进入镜像；alloc 只由 (require alloc) 拉入。
  (define runtime
    (append (read-runtime-file runtime-mem)
            (read-runtime-file runtime-rt)
            (if (requires-path? forms 'alloc)
                (read-runtime-file runtime-alloc)
                '())))
  (define paths (for/list ([f (in-list forms)]) (module-form-path f)))
  (for ([p (in-list '(rt rt.mem alloc))])
    (when (memq p paths)
      (error 'modules "user module path `~a` collides with the runtime library" p)))
  (append runtime forms))

(define (compile-program forms0 [entry 'main] [params (default-image-params)])
  (define forms (link-runtime forms0))
  (define graph (build-graph forms))
  (define map-form (module-graph-image-map graph))
  (define sigs (make-hash))
  (define checked '())
  (define bind-records '())             ; (path name key kind type symbol)

  (for ([path (in-list (module-graph-order graph))])
    (define form (hash-ref (module-graph-modules graph) path))
    (define scan (scan-module form))
    (define specs (module-scan-requires scan))
    (define resolved
      (for/list ([spec (in-list specs)])
        (cons (car (require-spec-paths spec))
              (resolve-require-spec spec sigs))))
    (define imports (install-imports resolved))
    (define import-origins
      (for*/hash ([g (in-list resolved)] [e (in-list (cdr g))])
        (values (car e) (car g))))
    (define m (parse-rt-module (if (symbol? path) (list path) path)
                               (module-scan-body scan)
                               #:imports imports
                               #:import-origins import-origins
                               #:provides (parse-provide-specs (module-scan-provides scan))))
    (define imported-funs
      (for/hash ([(name entry) (in-hash imports)] #:when (eq? (car entry) 'procedure))
        (values (fun-info-key (cdr entry)) (cdr entry))))
    (define tc (typecheck-module m #:funs imported-funs))
    (hash-set! sigs path (make-signature path (rt-module-exports tc)))
    ;; layout-bind（12 §6）：只认本模块自己定义的变量；链接侧稍后做
    (define defs (module-local-defs tc))
    (define binds (check-layout-bind-targets (parse-layout-binds (module-scan-layout-binds scan)) defs))
    (for ([b (in-list binds)])
      (define name (layout-bind-spec-name b))
      (define def (hash-ref defs name))
      (set! bind-records
            (append bind-records
                    (list (list path name (vector-ref def 3)
                                (layout-bind-spec-kind b)
                                (layout-bind-spec-type b)
                                (layout-bind-spec-symbol b))))))
    (set! checked (append checked (list tc))))

  ;; layout-bind 需要 image-map 的显式符号
  (when (and (pair? bind-records) (not map-form))
    (error 'modules "layout-bind requires exactly one image-map module"))

  ;; pinned 只给符号名：地址在 emit 时由 image-layout 解析（无循环依赖）
  (define pinned-names
    (for/hash ([r (in-list bind-records)])
      (values (list-ref r 2) (list-ref r 5))))
  (define bir0 (lower-program checked #:pinned pinned-names))
  ;; 先给 asm 绑定的标量槽选 home 寄存器，再让 vasm 把对应 vreg 固定到同一寄存器。
  (define bir1 (assign-slot-registers bir0))
  (define bir (elaborate-vasm bir1
                              #:effects vasm-instr-effects
                              #:native vasm-instr->native
                              #:normalize-preg normalize-physical-register))

  (define-values (sections collect-order)
    (collect-sections bir params entry (and map-form #t)))
  (define sizes (measure-sections sections params (image-params-target params)))

  (define layout0
    (and map-form
         (elaborate-image map-form
                          #:sizes sizes
                          #:module-order collect-order
                          #:pre-place (boot-pre-place sizes))))
  (define layout
    (and layout0 (let-values ([(l _pinned) (resolve-layout-bindings layout0 bind-records)]) l)))

  (define-values (image entry-addr build)
    ;; 这里不带 #:sections：final emit 要重新 collect 一次，让 (image …) 常量拿到真实地址
    (emit-image bir params entry #:image layout))
  (program-compilation graph checked bir sections sizes layout image entry-addr build))

;; boot 段先于所有 module section 分配：_start 必须落在 text 基址
(define (boot-pre-place sizes)
  (define boot '(d boot))
  (list (list boot 'text 'text (or (hash-ref sizes (list boot 'text) #f) 0))
        (list boot 'bss 'bss (or (hash-ref sizes (list boot 'bss) #f) 0))))

;; 本模块自己定义的 name -> #(kind type init? key)
(define (module-local-defs m)
  (define h (make-hash))
  (for ([d (in-list (rt-module-defs m))])
    (cond
      [(define-var-expr? d)
       (hash-set! h (key-name (define-var-expr-key d))
                  (vector 'variable (define-var-expr-type d)
                          (and (define-var-expr-init d) #t)
                          (define-var-expr-key d)))]
      [(define-fun-expr? d)
       (hash-set! h (key-name (define-fun-expr-key d))
                  (vector 'procedure (define-fun-expr-ret d) #f (define-fun-expr-key d)))]))
  h)

(define (read-program-files paths)
  (append*
   (for/list ([p (in-list paths)])
     (define path (if (path? p) p (string->path p)))
     (for/list ([stx (in-list (call-with-input-file path read-syntax-port))])
       (stx->datum stx)))))

(define (compile-program-files paths [entry 'main])
  (compile-program (read-program-files paths) entry))
