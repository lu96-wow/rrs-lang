#lang racket/base

;; Top-level scheme compile driver: scheme program + rt runtime/state modules
;; compiled into two world artifacts and composed through L3 image-plan.
;;
;; The scheme compiler and rt compiler remain separate engines; the only
;; cross-world link surface is L1 raw exports/imports plus the scheme L2 helper
;; manifest (validated against the rt world exports before scheme emission).

(provide compile-scheme-file
         compile-scheme-source
         compile-scheme-file-worlds
         compile-scheme-source-worlds
         compose-scheme-worlds
         scheme-world-image-plan
         write-scheme-image!
         scheme-compilation?
         scheme-compilation-source
         scheme-compilation-entry
         scheme-compilation-core-module
         scheme-compilation-final-module
         scheme-compilation-asm
         scheme-compilation-image
         scheme-compilation-rt-abi)

(require racket/list
         racket/file
         racket/match
         racket/path
         racket/runtime-path
         racket/string
         "../../rt/compiler/common/api.rkt"
         "../../rt/compiler/common/diagnostic.rkt"
         "../../rt/compiler/common/error.rkt"
         "../../rt/compiler/macro/api.rkt"
         "../../rt/compiler/flow/api.rkt"
         "../../rt/compiler/core/api.rkt"
         "../../rt/compiler/backend/profile.rkt"
         "../../rt/frontend/api.rkt"
         (prefix-in rt-reader: "../../rt/frontend/reader.rkt")
         (prefix-in mixed-reader: "mixed-reader.rkt")
         "boundary/helpers.rkt"
         "boundary/manifest.rkt"
         "../state/compiler/runtime-helpers.rkt"
         "datum.rkt"
         "program.rkt"
         "runtime-sources.rkt"
         "backend/profile.rkt"
         "../state/compiler/layout.rkt"
         "../state/compiler/world-init.rkt")

(define-runtime-path here ".")
(define rebuild-root (simplify-path (build-path here 'up 'up)))

;; ---------------------------------------------------------------------------
;; compilation result

(define (scheme-compilation? x) (tagged-list? x 'scheme-compilation))
(define (make-scheme-compilation source entry core final asm image rt-abi)
  (list 'scheme-compilation
        (list 'source source)
        (list 'entry entry)
        (list 'core-module core)
        (list 'final-module final)
        (list 'asm asm)
        (list 'image image)
        (list 'rt-abi rt-abi)))
(define (scheme-compilation-source c) (tagged-field c 'source))
(define (scheme-compilation-entry c) (tagged-field c 'entry))
(define (scheme-compilation-core-module c) (tagged-field c 'core-module))
(define (scheme-compilation-final-module c) (tagged-field c 'final-module))
(define (scheme-compilation-asm c) (tagged-field c 'asm))
(define (scheme-compilation-image c) (tagged-field c 'image))
(define (scheme-compilation-rt-abi c) (tagged-field c 'rt-abi))

(define (raise-if-diags! ds)
  (when (pair? ds) (raise-diagnostics! ds)))

;; ---------------------------------------------------------------------------
;; default runtime .rt sources compiled into the rt world
;;
;; The module list lives in runtime-sources.rkt and is shared with the
;; scheme/state runtime tests so both always compile the same runtime world.

(define (default-runtime-sources)
  (for/list ([path (in-list (runtime-module-paths rebuild-root))])
    (file->string path)))

;; ---------------------------------------------------------------------------
;; rt world construction

(define (rt-code-ret fun)
  (define t (core-fun-ret fun))
  (cond
    [(or (type-void? t) (type-never? t) (type-aggregate? t))
     (make-code-ret 'void)]
    [else (make-code-ret 'raw (type-width t))]))

(define (rt-code-export label fun layout)
  (define params
    (for/list ([p (in-list (frame-layout-params layout))])
      (match-define (list index offset kind width align) p)
      (make-code-abi-param index offset kind width align)))
  (make-code-export
   label
   (make-code-abi (frame-layout-size layout)
                  (frame-layout-header layout)
                  params
                  (rt-code-ret fun))))

(define (find-by-key alist key)
  (define p (findf (lambda (x) (equal? (car x) key)) alist))
  (and p (cdr p)))

(define (rt-world-exports rt-analysis rt-final rt-fm)
  (define funs
    (for/list ([f (in-list (core-module-funs rt-final))])
      (cons (core-fun-label f) f)))
  (define globals
    (for/list ([g (in-list (core-module-globals rt-final))])
      (cons (core-global-label g) g)))
  (define seen (make-hash))
  (define out-rev '())
  (define (add! label export)
    (define key (format "~s" (link-label->chain label)))
    (unless (hash-has-key? seen key)
      (hash-set! seen key #t)
      (set! out-rev (cons export out-rev))))
  (for ([mod (in-list (rt-program-analysis-modules rt-analysis))])
    (define analysis (cadr mod))
    (define decls (tagged-field analysis 'declarations))
    (for ([e (in-list (rt-declarations-exports decls))]
          #:when (eq? (export-decl-space e) 'value))
      (define key (export-decl-key e))
      (define fd (decl-fun decls key))
      (define gd (decl-global decls key))
      (cond
        [fd
         (define label (fun-decl-label fd))
         (define fun (find-by-key funs label))
         (define layout (frame-map-layout rt-fm label))
         (when (and fun layout)
           (add! label (rt-code-export label fun layout)))]
        [gd
         (define label (global-decl-label gd))
         (define global (find-by-key globals label))
         (when global
           (define t (core-global-type global))
           (define size (if (type-aggregate? t) (type-size t) (type-width t)))
           (add! label (make-data-export label size (type-align t))))])))
  ;; rt-runtime-helpers label referenced by scheme init-desc / GC underflow
  ;; records.  It is local to rt-text, not a module export.
  (add! 'underflow_entry
        (make-code-export 'underflow_entry
                          (make-code-abi 64 24 '() (make-code-ret 'void))))
  (reverse out-rev))

(define (export->import e)
  (case (export-kind e)
    [(code) (make-code-import (export-symbol e) (export-abi e))]
    [(data) (make-data-import (export-symbol e)
                              (export-size e) (export-align e))]
    [(section-anchor)
     (make-anchor-import (export-symbol e)
                         (export-section e) (export-position e))]
    [else
     (raise-arguments-error 'scheme-driver
                            "unsupported rt export kind"
                            "export" e)]))

;; Runtime world compilation is deterministic and independent of the user
;; scheme program when no user rt modules are present; memoize that common case
;; per driver process.
(define runtime-world-cache (make-hash))

(define (validate-user-rt-manifests! rt-manifests rt-exports)
  (for ([(path provider) (in-hash rt-manifests)])
    (define manifest
      (cond
        [(scheme-boundary-manifest? provider)
         (validate-scheme-boundary-manifest provider)
         provider]
        [(list? provider)
         (make-scheme-boundary-manifest
          (for/list ([e (in-list provider)]) (validate-boundary-entry e)))]
        [else
         (raise-arguments-error 'scheme-driver
                                "rt manifest must be a manifest or entry list"
                                "module" path "provider" provider)]))
    (raise-if-diags!
     (boundary-manifest-diagnostics manifest rt-exports))))

(define (finish-rt-world rt-analysis)
  (define rt-core (rt-program-analysis-core-module rt-analysis))
  (define-values (backend backend-diags)
    (run-backend-module-flow/profile rt-profile rt-core))
  (raise-if-diags! backend-diags)
  (define rt-final (flow-result-ref backend 'final-module))
  (define rt-fm (flow-result-ref backend 'frame-map))
  (define rt-asm (flow-result-ref backend 'asm))
  (define rt-exports (rt-world-exports rt-analysis rt-final rt-fm))
  ;; Scheme-owned built-in helper manifests (general runtime + state runtime)
  ;; must match the actual rt ABI.
  (define helper-manifest
    (make-scheme-boundary-manifest
     (append (scheme-runtime-helper-entries)
             (state-runtime-helper-entries))))
  (define helper-diags
    (boundary-manifest-diagnostics helper-manifest rt-exports))
  (raise-if-diags! helper-diags)
  (define sections
    (filter
     (lambda (s) (pair? (section-items s)))
     (list (make-section 'rt-text 'code 4 (asm-items rt-asm))
           (make-section 'rt-data 'data 8 (emit-module-globals rt-final))
           (make-section 'rt-rodata 'data 8
                         (emit-module-metadata/profile rt-profile rt-final rt-fm)))))
  (values rt-analysis rt-final rt-fm rt-exports
          (make-world-artifact 'rt sections rt-exports '())))

(define (compile-rt-world runtime-sources rt-scope-world)
  (define cache-key (string-join runtime-sources "\n"))
  (define cached (hash-ref runtime-world-cache cache-key #f))
  (if cached
      (apply values cached)
      (let-values ([(analysis final fm exports world)
                    (compile-rt-world/uncached runtime-sources rt-scope-world)])
        (hash-set! runtime-world-cache cache-key
                   (list analysis final fm exports world))
        (values analysis final fm exports world))))

(define (compile-rt-world/uncached runtime-sources rt-scope-world)
  (define source (string-join runtime-sources "\n"))
  (define modules (rt-reader:read-program-string source 'scheme-rt-runtime))
  (define program (expand-program modules #:scope-world rt-scope-world))
  (define-values (rt-analysis rt-diags)
    (analyze-rt-runtime-program-analysis program
                                        #:image-init? #f
                                        #:scope-world rt-scope-world))
  (raise-if-diags! rt-diags)
  (finish-rt-world rt-analysis))

(define (compile-rt-world-from-program program rt-scope-world)
  (define-values (rt-analysis rt-diags)
    (analyze-rt-runtime-program-analysis program
                                        #:image-init? #f
                                        #:scope-world rt-scope-world))
  (raise-if-diags! rt-diags)
  (finish-rt-world rt-analysis))

;; ---------------------------------------------------------------------------
;; scheme world construction

(define (scheme-start-export final-scheme fm entry-label)
  (define fun
    (findf (lambda (f) (equal? (core-fun-label f) entry-label))
           (core-module-funs final-scheme)))
  (define layout (frame-map-layout fm entry-label))
  (unless (and fun layout)
    (raise-arguments-error 'scheme-driver
                           "entry function has no frame layout"
                           "entry" entry-label))
  (define params
    (for/list ([p (in-list (frame-layout-params layout))])
      (match-define (list index offset kind width align) p)
      (unless (memq kind '(raw value ptr))
        (raise-arguments-error 'scheme-driver
                               "bad scheme entry param kind" "param" p))
      (make-code-abi-param index offset 'raw width align)))
  (make-code-export
   entry-label
   (make-code-abi (frame-layout-size layout)
                  (frame-layout-header layout)
                  params
                  (make-code-ret 'raw 8))))

(define (scheme-boot-export)
  (make-code-export 'scheme-boot
                    (make-code-abi 24 24 '() (make-code-ret 'void))))

;; ---------------------------------------------------------------------------
;; L3 image-plan composition

(define (ordered-image-sections scheme-sections rt-sections)
  (define all
    (append
     (for/list ([s (in-list scheme-sections)])
       (list 'scheme (section-name s)))
     (for/list ([s (in-list rt-sections)])
       (list 'rt (section-name s)))))
  (define preferred
    '((scheme boot)
      (scheme scheme-text)
      (rt rt-text)
      (rt rt-data)
      (rt rt-rodata)
      (scheme scheme-data)
      (scheme scheme-rodata)
      (scheme boundary-rodata)
      (scheme world-context)
      (scheme rt-stack)
      (scheme rt-arena)
      (scheme scheme-stack-arena)
      (scheme scheme-snapshot-arena)
      (scheme scheme-heap-a)
      (scheme scheme-heap-b)
      (scheme scheme-runtime-state)))
  (define key-set
    (for/hash ([k (in-list all)]) (values k #t)))
  (define ordered
    (filter (lambda (k) (hash-has-key? key-set k)) preferred))
  (unless (= (length ordered) (length all))
    (raise-arguments-error 'scheme-driver
                           "image section order is missing artifact sections"
                           "all" all "ordered" ordered))
  ordered)

(define (scheme-world-image-plan scheme-world rt-world start-label)
  (make-image-plan
   '(scheme rt)
   (make-image-ref 'scheme 'scheme-boot)
   (make-image-ref 'scheme start-label)
   (make-image-ref 'scheme 'init-desc)
   (make-image-ref 'scheme 'world-context)
   (ordered-image-sections
    (world-artifact-sections scheme-world)
    (world-artifact-sections rt-world))))

(define (compose-scheme-worlds scheme-world rt-world start-label
                               #:base [base default-image-base])
  (compose-image (list scheme-world rt-world)
                 (scheme-world-image-plan scheme-world rt-world start-label)
                 #:base base))

(define (compose-scheme-image scheme-world rt-world start-label base)
  (compose-scheme-worlds scheme-world rt-world start-label #:base base))

;; ---------------------------------------------------------------------------
;; program input

(define (module-form-path stx)
  (define d (stx->datum stx))
  (and (pair? d) (eq? (car d) 'module) (cadr d)))

(define (module-form-language stx)
  (define d (stx->datum stx))
  (and (pair? d) (eq? (car d) 'module) (caddr d)))

(define (last-user-module-path modules)
  (define paths
    (for/list ([m (in-list modules)]
               #:when (module-form-path m))
      (module-form-path m)))
  (and (pair? paths) (car (reverse paths))))

(define (modules-have-rt? modules)
  (for/or ([m (in-list modules)])
    (eq? (module-form-language m) 'rt)))

(define (merge-module-stxs module-lists)
  (define seen (make-hash))
  (define out-rev '())
  (for ([mods (in-list module-lists)])
    (for ([m (in-list mods)])
      (define key (or (module-form-path m) m))
      (unless (hash-has-key? seen key)
        (hash-set! seen key #t)
        (set! out-rev (cons m out-rev)))))
  (reverse out-rev))

(define (analyze-scheme! program entry-mod-info scope-world rt-manifests)
  (define-values (analysis diags)
    (analyze-scheme-program program entry-mod-info
                            #:rt-providers rt-manifests
                            #:scope-world scope-world))
  (raise-if-diags! diags)
  analysis)

(struct built-worlds
  (source entry-label scheme-core scheme-final scheme-asm
          scheme-world rt-world start-label)
  #:transparent)

(define (build-worlds user-modules entry-mod-info source
                      #:expected [expected #f]
                      #:runtime-sources [runtime-sources #f]
                      #:rt-manifests [rt-manifests (hash)])
  (define rt-sources (if runtime-sources runtime-sources (default-runtime-sources)))
  (define user-has-rt? (modules-have-rt? user-modules))
  (define-values (rt-analysis rt-final rt-fm rt-exports rt-world
                              scheme-program scheme-scope-world)
    (if user-has-rt?
        (let* ([rt-scope-world (make-scope-world)]
               [runtime-source (string-join rt-sources "\n")]
               [runtime-modules
                (rt-reader:read-program-string runtime-source 'scheme-rt-runtime)]
               [combined-modules (merge-module-stxs (list user-modules runtime-modules))]
               [combined-world (make-scope-world)]
               [program (expand-program combined-modules
                                        #:scope-world combined-world)]
               [vals (let-values ([(a f fm ex w)
                                   (compile-rt-world-from-program
                                    program combined-world)])
                       (list a f fm ex w))])
          (values (list-ref vals 0) (list-ref vals 1) (list-ref vals 2)
                  (list-ref vals 3) (list-ref vals 4)
                  program combined-world))
        (let* ([rt-scope-world (make-scope-world)]
               [vals (let-values ([(a f fm ex w)
                                   (compile-rt-world rt-sources rt-scope-world)])
                       (list a f fm ex w))]
               [scheme-scope-world (make-scope-world)]
               [scheme-program (expand-program user-modules
                                               #:scope-world scheme-scope-world)])
          (values (list-ref vals 0) (list-ref vals 1) (list-ref vals 2)
                  (list-ref vals 3) (list-ref vals 4)
                  scheme-program scheme-scope-world))))
  (validate-user-rt-manifests! rt-manifests rt-exports)
  (define analysis
    (analyze-scheme! scheme-program entry-mod-info
                     scheme-scope-world rt-manifests))
  (define scheme-core (scheme-program-analysis-core-module analysis))
  (define entry-label
    (s-entry-label (scheme-program-analysis-entry analysis)))
  (define start-label (scheme-program-analysis-start-label analysis))
  (define-values (backend backend-diags)
    (run-backend-module-flow/profile
     scheme-profile scheme-core
     #:options (list (cons 'boundary-exports rt-exports))))
  (raise-if-diags! backend-diags)
  (define final-scheme (flow-result-ref backend 'final-module))
  (define fm (flow-result-ref backend 'frame-map))
  (define scheme-asm (flow-result-ref backend 'asm))
  (define boot-section
    (make-section
     'boot 'code 4
     (append (scheme-boot-items start-label 'scheme-halt #:expected expected)
             (scheme-world-init-code-items rt-fm))))
  (define sections
    (filter
     (lambda (s) (pair? (section-items s)))
     (append
      (list
       boot-section
       (make-section 'scheme-text 'code 4 (asm-items scheme-asm))
       (make-section 'scheme-data 'data 8 (emit-module-globals final-scheme))
       (make-section 'scheme-rodata 'data 8
                     (emit-module-metadata/profile scheme-profile
                                                   final-scheme fm))
       (make-section 'boundary-rodata 'data 8
                     (scheme-world-init-desc-items
                      #:entry-label start-label)))
      (scheme-boot-data-sections))))
  (define exports
    (list (scheme-boot-export)
          (scheme-start-export final-scheme fm start-label)
          (make-data-export 'init-desc init-desc-size 8)
          (make-data-export 'world-context world-context-size 16)))
  (define imports (map export->import rt-exports))
  (define scheme-world
    (make-world-artifact 'scheme sections exports imports))
  (built-worlds source entry-label scheme-core final-scheme scheme-asm
                scheme-world rt-world start-label))

(define (finish-compilation w #:base [base default-image-base])
  (define image
    (compose-scheme-image (built-worlds-scheme-world w)
                          (built-worlds-rt-world w)
                          (built-worlds-start-label w)
                          base))
  (make-scheme-compilation
   (built-worlds-source w)
   (built-worlds-entry-label w)
   (built-worlds-scheme-core w)
   (built-worlds-scheme-final w)
   (built-worlds-scheme-asm w)
   image
   (world-artifact-exports (built-worlds-rt-world w))))

(define (compile-scheme-source source [name '<scheme>]
                               #:module-path [module-path #f]
                               #:base [base default-image-base]
                               #:expected [expected #f]
                               #:runtime-sources [runtime-sources #f]
                               #:rt-manifests [rt-manifests (hash)])
  (with-diagnostic-boundary
   (lambda ()
     (define user-modules
       (mixed-reader:read-program-string source name #:module-path module-path))
     (define entry-path (last-user-module-path user-modules))
     (define entry-mod-info (and entry-path (entry-module entry-path)))
     (finish-compilation
      (build-worlds user-modules entry-mod-info name
                    #:expected expected
                    #:runtime-sources runtime-sources
                    #:rt-manifests rt-manifests)
      #:base base))))

(define (compile-scheme-file path
                             #:base [base default-image-base]
                             #:expected [expected #f]
                             #:runtime-sources [runtime-sources #f]
                             #:rt-manifests [rt-manifests (hash)])
  (with-diagnostic-boundary
   (lambda ()
     (define-values (user-modules entry-module)
       (mixed-reader:read-program-file path))
     (finish-compilation
      (build-worlds user-modules entry-module path
                    #:expected expected
                    #:runtime-sources runtime-sources
                    #:rt-manifests rt-manifests)
      #:base base))))

(define (compile-scheme-source-worlds source [name '<scheme>]
                                      #:module-path [module-path #f]
                                      #:expected [expected #f]
                                      #:runtime-sources [runtime-sources #f]
                                      #:rt-manifests [rt-manifests (hash)])
  (with-diagnostic-boundary
   (lambda ()
     (define user-modules
       (mixed-reader:read-program-string source name #:module-path module-path))
     (define entry-path (last-user-module-path user-modules))
     (define entry-mod-info (and entry-path (entry-module entry-path)))
     (define w (build-worlds user-modules entry-mod-info name
                             #:expected expected
                             #:runtime-sources runtime-sources
                             #:rt-manifests rt-manifests))
     (values (built-worlds-scheme-world w)
             (built-worlds-rt-world w)))))

(define (compile-scheme-file-worlds path
                                     #:expected [expected #f]
                                     #:runtime-sources [runtime-sources #f]
                                     #:rt-manifests [rt-manifests (hash)])
  (with-diagnostic-boundary
   (lambda ()
     (define-values (user-modules entry-module)
       (mixed-reader:read-program-file path))
     (define w (build-worlds user-modules entry-module path
                             #:expected expected
                             #:runtime-sources runtime-sources
                             #:rt-manifests rt-manifests))
     (values (built-worlds-scheme-world w)
             (built-worlds-rt-world w)))))

(define (write-scheme-image! image path)
  (call-with-output-file path
    #:exists 'replace
    (lambda (out) (write-bytes (image->bytes image) out))))
