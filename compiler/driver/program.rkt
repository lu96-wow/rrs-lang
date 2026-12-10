#lang racket/base

;; 整程序编译（14 §6 阶段 4/4b/4c）
;;
;; 主干状态：
;;   forms ──analyze-program──> program-analysis
;;         ──assemble-program─> assembled-program（BIR + sections + sizes + layout）
;;         ──emit-image───────> 段字节 + flat 镜像
;;
;; analyze：module graph、逐模块 parse/typecheck/signature、layout-bind 请求。
;; assemble：lower → slot-regs → vasm → collect → measure → layout link。
;; emit：用最终 layout 编码。
;;
;; 关键不变量（13 §7）：**度量先于 link，编码晚于 link**（E8）。

(provide (struct-out program-compilation)
         (struct-out rt-entry)
         compile-program
         compile-program-files
         read-program-files)

(require racket/list
         racket/port
         racket/runtime-path
         "../syntax/api.rkt"
         "../modules/api.rkt"
         "../layout/api.rkt"
         "../rt/api.rkt"
         "../asm/api.rkt"
         "../bir/api.rkt"
         "../vasm/api.rkt"
         "../backend/api.rkt")

(struct program-compilation
  (graph checked bir sections sizes layout rt-entry image entry build) #:transparent)
;; rt-entry : #f | (rt-entry path name key)

;; 阶段状态。字段只增不改，pass 之间不靠位置参数/可变累加器传递。
(struct module-analysis (checked bind-requests rt-entries asm) #:transparent)
(struct program-analysis (graph layout-form checked bind-requests rt-entry asm-modules) #:transparent)
(struct assembled-program (bir sections sizes layout) #:transparent)

;; bind-rt-entry 的驱动侧结果：显式声明唯一的 rt 入口函数。
(struct rt-entry (path name key) #:transparent)

(define-runtime-path runtime-rt "../../runtime/rt/rt.rt")
(define-runtime-path runtime-mem "../../runtime/rt/mem.rt")
(define-runtime-path runtime-alloc "../../runtime/alloc/alloc.rt")
(define-runtime-path runtime-boot "../../runtime/rt/boot.asm")

;; 运行时库作为普通 rt module 链接（阶段 5）。
;; runtime core 自动链接；用户仍要显式 (require rt) 才拿到 API。
(define (read-runtime-file path)
  (map stx->datum (call-with-input-file path read-syntax-port)))

(define (requires-path? forms path)
  (for/or ([form (in-list forms)])
    (for/or ([spec (in-list (module-form-require-specs form))])
      (memq path (require-spec-paths spec)))))

(define (form-has-bind-rt-entry? form)
  (for/or ([d (in-list (module-form-body form))])
    (and (pair? d) (eq? (car d) 'bind-rt-entry))))

(define (link-runtime forms)
  ;; core runtime 总是进入镜像；alloc 只由 (require alloc) 拉入。
  ;; 使用 bind-rt-entry 时自动链接通用 asm boot。
  (define runtime
    (append (read-runtime-file runtime-mem)
            (read-runtime-file runtime-rt)
            (if (requires-path? forms 'alloc)
                (read-runtime-file runtime-alloc)
                '())
            (if (for/or ([f (in-list forms)]) (form-has-bind-rt-entry? f))
                (read-runtime-file runtime-boot)
                '())))
  (define paths (for/list ([f (in-list forms)]) (module-form-path f)))
  (for ([p (in-list '(rt rt.mem alloc rt.boot))])
    (when (memq p paths)
      (error 'modules "user module path `~a` collides with the runtime library" p)))
  (append runtime forms))

;; ---------------------------------------------------------------------------
;; 主干

(define (compile-program forms0 [entry 'main] [params (default-image-params)])
  (define analysis (analyze-program (link-runtime forms0)))
  (define assembled (assemble-program analysis params entry))
  (define bir (assembled-program-bir assembled))
  (define layout (assembled-program-layout assembled))
  ;; emit 重新 collect 一次，让 (image …) 常量拿到最终地址；
  ;; collect/measure 的内容与 assemble 时一致，尺寸不会漂移。
  (define asm-sections (analysis-asm-sections analysis))
  (define rt-entry-fn-key (and (program-analysis-rt-entry analysis)
                               (rt-entry-key (program-analysis-rt-entry analysis))))
  (unless (and layout (layout-entry layout))
    (error 'modules "full image requires a layout (entry …) declaration"))
  (unless rt-entry-fn-key
    (error 'modules "full image requires exactly one bind-rt-entry"))
  (define-values (image entry-addr build)
    (emit-image bir params #:image layout #:extra-sections asm-sections
                #:entry-chain (layout-entry layout)
                #:rt-entry rt-entry-fn-key))
  (program-compilation (program-analysis-graph analysis)
                       (program-analysis-checked analysis)
                       bir
                       (assembled-program-sections assembled)
                       (assembled-program-sizes assembled)
                       layout
                       (program-analysis-rt-entry analysis)
                       image entry-addr build))

;; ---------------------------------------------------------------------------
;; analyze：module graph -> 逐模块 checked program + layout-bind 请求

(define (analyze-program forms)
  (define graph (build-graph forms))
  (define layout-form (module-graph-layout graph))
  (define order (module-graph-order graph))
  (define rt-entry-chain
    (let ([chains
           (append*
            (for/list ([p (in-list order)])
              (define form (hash-ref (module-graph-modules graph) p))
              (define scan (scan-module form))
              (for/list ([r (in-list (parse-bind-rt-entries (module-scan-rt-entries scan)))])
                (append (path-list p) (list (raw-rt-entry-name r))))))])
      (and (= 1 (length chains)) (car chains))))
  (define sigs (make-hash))
  (define modules
    (for/list ([path (in-list order)])
      (analyze-module (hash-ref (module-graph-modules graph) path) path sigs rt-entry-chain)))
  (define bind-requests (append* (map module-analysis-bind-requests modules)))
  (when (and (pair? bind-requests) (not layout-form))
    (error 'modules "layout-bind requires exactly one layout module"))
  (define rt-entries (append* (map module-analysis-rt-entries modules)))
  (when (> (length rt-entries) 1)
    (error 'modules "exactly one bind-rt-entry is allowed per program; got ~a: ~a"
           (length rt-entries)
           (map (lambda (e) (format "~a.~a" (rt-entry-path e) (rt-entry-name e))) rt-entries)))
  (define asm-modules (filter values (map module-analysis-asm modules)))
  (program-analysis graph layout-form
                    (filter values (map module-analysis-checked modules))
                    bind-requests
                    (and (pair? rt-entries) (car rt-entries))
                    asm-modules))

(define (analyze-module form path sigs rt-entry-chain)
  (define scan (scan-module form))
  (case (module-form-lang form)
    [(asm) (analyze-asm-module form path scan sigs rt-entry-chain)]
    [else (analyze-rt-module form path scan sigs)]))

(define (analyze-rt-module form path scan sigs)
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
  ;; 链接侧（符号/kind/flags/size/align）在 assemble 的 layout link 做。
  (define defs (module-local-defs tc))
  (define binds (check-layout-bind-targets
                 (parse-layout-binds (module-scan-layout-binds scan))
                 defs))
  (define rt-entry-specs (parse-bind-rt-entries (module-scan-rt-entries scan)))
  (define rt-entries (check-rt-entry-targets path tc rt-entry-specs))
  (module-analysis tc (map (lambda (b) (bind-request path defs b)) binds) rt-entries #f))

;; asm module：require 只用于把 label 放进可见表；不跑 rt parse/typecheck。
(define (analyze-asm-module form path scan sigs rt-entry-chain)
  (define specs (module-scan-requires scan))
  (define resolved
    (for/list ([spec (in-list specs)])
      (require-group (car (require-spec-paths spec))
                     (resolve-require-spec spec sigs))))
  (define imports (make-hash))
  (for ([g (in-list resolved)])
    (define gp (path-list (require-group-path g)))
    (for ([e (in-list (require-group-entries g))])
      (define local (car e))
      (define entry (cdr e))
      (define chain
        (case (car entry)
          [(procedure) (append gp (list (key-name (fun-info-key (cdr entry)))))]
          [(label) (cdr entry)]
          [else
           (error 'modules "asm module ~a cannot require ~a from ~a (kind ~a)"
                  path local (require-group-path g) (car entry))]))
      (when (hash-has-key? imports local)
        (unless (equal? (hash-ref imports local) chain)
          (error 'modules "asm import name ~a comes from two different labels" local)))
      (hash-set! imports local chain)))
  ;; 通用 boot.asm 可以用 rt-entry 这个名字引用全程序唯一的 bind-rt-entry。
  (when rt-entry-chain
    (hash-set! imports 'rt-entry rt-entry-chain))
  (define am (parse-asm-module path (module-scan-body scan)
                               (module-scan-provides scan) imports))
  (hash-set! sigs path
             (make-signature path
                             (for/hash ([(name chain) (in-hash (asm-module-exports am))])
                               (values name (cons 'label chain)))))
  (module-analysis #f '() '() am))

(define (path-list p) (if (symbol? p) (list p) p))

;; bind-rt-entry：必须是本模块自己定义的、无参数的 define-fun。
;; 全程序唯一性在 analyze-program 收口。
(define (check-rt-entry-targets path m specs)
  (for/list ([r (in-list specs)])
    (define name (raw-rt-entry-name r))
    (define d
      (findf (lambda (d)
               (and (define-fun-expr? d)
                    (eq? (key-name (define-fun-expr-key d)) name)))
             (rt-module-defs m)))
    (unless d
      (error 'modules "bind-rt-entry ~a.~a: must name a define-fun in this module"
             path name))
    (unless (null? (define-fun-expr-formals d))
      (error 'modules "bind-rt-entry ~a.~a: entry function must take no parameters"
             path name))
    (rt-entry path name (define-fun-expr-key d))))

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
;; asm -> b-section

(define (analysis-asm-sections analysis)
  (map asm-module->b-section (program-analysis-asm-modules analysis)))

(define (asm-module->b-section am)
  (define path (asm-module-path am))
  (define head (append path '(text)))
  (define blocks
    (append
     (list (cons 'block (cons (list head) '())))
     (for/list ([b (in-list (asm-module-blocks am))])
       (cons 'block (cons (list (asm-block-label b)) (asm-block-instrs b))))))
  (b-section (list path 'text) blocks '()
             (append (list head)
                     (for/list ([b (in-list (asm-module-blocks am))])
                       (asm-block-label b)))))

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
  (define asm-sections (analysis-asm-sections analysis))
  ;; 全镜像必须由 layout (entry …) 指定入口；bind-rt-entry 指定 rt 首帧。
  (define layout-form (program-analysis-layout-form analysis))
  (define layout-entry
    (and layout-form
         (for/first ([d (in-list (module-form-body layout-form))]
                     #:when (and (pair? d) (eq? (car d) 'entry)))
           (cadr d))))
  (unless layout-entry
    (error 'modules "full image requires a layout (entry …) declaration"))
  (define rt-entry-fn-key (and (program-analysis-rt-entry analysis)
                               (rt-entry-key (program-analysis-rt-entry analysis))))
  (unless rt-entry-fn-key
    (error 'modules "full image requires exactly one bind-rt-entry"))
  (define asm-order (for/list ([am (in-list (program-analysis-asm-modules analysis))])
                      (asm-module-path am)))
  (define-values (sections collect-order)
    (collect-sections bir params (and layout-form #t)
                      #:extra-sections asm-sections
                      #:extra-modules asm-order
                      #:rt-entry rt-entry-fn-key))
  (define sizes (measure-sections sections params (image-params-target params)))
  (define module-order collect-order)
  (define layout0
    (and (program-analysis-layout-form analysis)
         (elaborate-layout (program-analysis-layout-form analysis)
                          #:sizes sizes
                          #:module-order module-order
                          #:pre-place '())))
  (define layout
    (and layout0
         (let-values ([(l _pinned) (resolve-layout-bindings
                                    layout0
                                    (program-analysis-bind-requests analysis))])
           l)))
  (assembled-program bir sections sizes layout))

;; pinned 只给符号名：地址在 emit 时由 layout 解析（无循环依赖）
(define (pinned-names analysis)
  (for/hash ([r (in-list (program-analysis-bind-requests analysis))])
    (values (layout-bind-request-key r)
            (layout-bind-request-symbol r))))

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
