#lang racket/base

;; 整程序编译（14 §6 阶段 4/4b/4c）
;;
;; 主干状态：
;;   forms ──analyze-program──> program-analysis
;;         ──assemble-program─> assembled-program（BIR + sections + sizes + layout）
;;         ──emit-image───────> 段字节 + flat 镜像
;;
;; analyze：module graph、逐模块 parse/typecheck/signature、layout-bind 请求。
;; assemble：lower → slot-regs → vasm → collect → measure → image-map link。
;; emit：用最终 image-layout 编码。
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

;; 阶段状态。字段只增不改，pass 之间不靠位置参数/可变累加器传递。
(struct module-analysis (checked bind-requests) #:transparent)
(struct program-analysis (graph map-form checked bind-requests) #:transparent)
(struct assembled-program (bir sections sizes image-layout) #:transparent)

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

;; ---------------------------------------------------------------------------
;; 主干

(define (compile-program forms0 [entry 'main] [params (default-image-params)])
  (define analysis (analyze-program (link-runtime forms0)))
  (define assembled (assemble-program analysis params entry))
  (define bir (assembled-program-bir assembled))
  (define layout (assembled-program-image-layout assembled))
  ;; emit 重新 collect 一次，让 (image …) 常量拿到最终地址；
  ;; collect/measure 的内容与 assemble 时一致，尺寸不会漂移。
  (define-values (image entry-addr build)
    (emit-image bir params entry #:image layout))
  (program-compilation (program-analysis-graph analysis)
                       (program-analysis-checked analysis)
                       bir
                       (assembled-program-sections assembled)
                       (assembled-program-sizes assembled)
                       layout
                       image entry-addr build))

;; ---------------------------------------------------------------------------
;; analyze：module graph -> 逐模块 checked program + layout-bind 请求

(define (analyze-program forms)
  (define graph (build-graph forms))
  (define map-form (module-graph-image-map graph))
  (define order (module-graph-order graph))
  (define sigs (make-hash))
  (define modules
    (for/list ([path (in-list order)])
      (analyze-module (hash-ref (module-graph-modules graph) path) path sigs)))
  (define bind-requests (append* (map module-analysis-bind-requests modules)))
  (when (and (pair? bind-requests) (not map-form))
    (error 'modules "layout-bind requires exactly one image-map module"))
  (program-analysis graph map-form
                    (map module-analysis-checked modules)
                    bind-requests))

(define (analyze-module form path sigs)
  (define scan (scan-module form))
  (define specs (module-scan-requires scan))
  (define resolved
    (for/list ([spec (in-list specs)])
      (require-group (car (require-spec-paths spec))
                     (resolve-require-spec spec sigs))))
  (define imports (install-imports resolved))
  (define import-origins
    (for*/hash ([g (in-list resolved)] [e (in-list (require-group-entries g))])
      (values (car e) (require-group-path g))))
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
  ;; layout-bind（12 §6）：模块侧只认本模块自己定义的变量；
  ;; 链接侧（符号/kind/flags/size/align）在 assemble 的 image-map link 做。
  (define defs (module-local-defs tc))
  (define binds (check-layout-bind-targets
                 (parse-layout-binds (module-scan-layout-binds scan))
                 defs))
  (module-analysis tc (map (lambda (b) (bind-request path defs b)) binds)))

(define (bind-request path defs b)
  (define name (layout-bind-spec-name b))
  (define def (hash-ref defs name))
  (layout-bind-request path name (module-def-key def)
                       (layout-bind-spec-kind b)
                       (layout-bind-spec-type b)
                       (layout-bind-spec-symbol b)))

;; 本模块自己定义的 name -> module-def
(define (module-local-defs m)
  (for/fold ([h (make-hash)]) ([d (in-list (rt-module-defs m))])
    (cond
      [(define-var-expr? d)
       (hash-set! h (key-name (define-var-expr-key d))
                  (module-def 'variable
                              (define-var-expr-type d)
                              (and (define-var-expr-init d) #t)
                              (define-var-expr-key d)))]
      [(define-fun-expr? d)
       (hash-set! h (key-name (define-fun-expr-key d))
                  (module-def 'procedure
                              (define-fun-expr-ret d)
                              #f
                              (define-fun-expr-key d)))])
    h))

;; ---------------------------------------------------------------------------
;; assemble：BIR -> 布局（不含最终编码）

(define (assemble-program analysis params entry)
  (define bir0 (lower-program (program-analysis-checked analysis)
                              #:pinned (pinned-names analysis)))
  ;; 先给 asm 绑定的标量槽选 home 寄存器，再让 vasm 把对应 vreg 固定到同一寄存器。
  (define bir1 (assign-slot-registers bir0))
  (define bir (elaborate-vasm bir1
                              #:effects vasm-instr-effects
                              #:native vasm-instr->native
                              #:normalize-preg normalize-physical-register))
  (define-values (sections collect-order)
    (collect-sections bir params entry (and (program-analysis-map-form analysis) #t)))
  (define sizes (measure-sections sections params (image-params-target params)))
  (define layout0
    (and (program-analysis-map-form analysis)
         (elaborate-image (program-analysis-map-form analysis)
                          #:sizes sizes
                          #:module-order collect-order
                          #:pre-place (boot-pre-place sizes))))
  (define layout
    (and layout0
         (let-values ([(l _pinned) (resolve-layout-bindings
                                    layout0
                                    (program-analysis-bind-requests analysis))])
           l)))
  (assembled-program bir sections sizes layout))

;; pinned 只给符号名：地址在 emit 时由 image-layout 解析（无循环依赖）
(define (pinned-names analysis)
  (for/hash ([r (in-list (program-analysis-bind-requests analysis))])
    (values (layout-bind-request-key r)
            (layout-bind-request-symbol r))))

;; boot 段先于所有 module section 分配：_start 必须落在 text 基址
(define (boot-pre-place sizes)
  (define boot '(d boot))
  (list (list boot 'text 'text (or (hash-ref sizes (list boot 'text) #f) 0))
        (list boot 'bss 'bss (or (hash-ref sizes (list boot 'bss) #f) 0))))

;; ---------------------------------------------------------------------------
;; 文件入口

(define (read-program-files paths)
  (append*
   (for/list ([p (in-list paths)])
     (define path (if (path? p) p (string->path p)))
     (for/list ([stx (in-list (call-with-input-file path read-syntax-port))])
       (stx->datum stx)))))

(define (compile-program-files paths [entry 'main])
  (define p (if (path? paths) (list paths) paths))
  (compile-program (read-program-files p) entry))
