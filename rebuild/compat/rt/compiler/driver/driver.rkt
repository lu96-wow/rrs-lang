#lang racket/base

;; Top-level rt compile driver (clean rt-only pipeline).
;;
;;   source
;;     -> rt reader / loader
;;     -> shared macro frontend
;;     -> rt program analysis (provider-first multi-module projection)
;;     -> profile-driven rt backend -> rt world artifact
;;     -> linker -> flat image
;;
;; All intermediate data is printable s-exp; errors are raised only at this
;; driver boundary from pass diagnostics.

(provide compile-rt-file
         compile-rt-source
         compile-rt-file-world
         compile-rt-source-world
         write-image!
         default-output-path
         compilation?
         compilation-source
         compilation-module-path
         compilation-entry-function
         compilation-core-module
         compilation-final-module
         compilation-asm
         compilation-image
         compilation->datum)

(require racket/list
         racket/match
         racket/path
         racket/port
         "../common/api.rkt"
         "../common/diagnostic.rkt"
         "../common/error.rkt"
         "../macro/api.rkt"
         "../../frontend/api.rkt"
         "../flow/api.rkt"
         "../core/api.rkt"
         "../core/backend-flow.rkt"
         "../core/rt-boot.rkt"
         "../core/rt-abi.rkt"
         "../core/world-init.rkt"
         "../backend/profile.rkt"
         "../core/link-contract.rkt")

;; ---------------------------------------------------------------------------
;; compilation result

(define (compilation? x) (tagged-list? x 'compilation))
(define (make-compilation source module-path entry-function core-module
                          final-module asm image)
  (list 'compilation
        (list 'source source)
        (list 'module-path module-path)
        (list 'entry-function entry-function)
        (list 'core-module core-module)
        (list 'final-module final-module)
        (list 'asm asm)
        (list 'image image)))
(define (compilation-source c) (tagged-field c 'source))
(define (compilation-module-path c) (tagged-field c 'module-path))
(define (compilation-entry-function c) (tagged-field c 'entry-function))
(define (compilation-core-module c) (tagged-field c 'core-module))
(define (compilation-final-module c) (tagged-field c 'final-module))
(define (compilation-asm c) (tagged-field c 'asm))
(define (compilation-image c) (tagged-field c 'image))

(define (compilation->datum c)
  (list 'compilation
        (list 'source (compilation-source c))
        (list 'module-path (compilation-module-path c))
        (list 'entry-function (compilation-entry-function c))
        (list 'core-module (compilation-core-module c))
        (list 'final-module (compilation-final-module c))
        (list 'asm (asm->datum (compilation-asm c)))
        (list 'image (image->datum (compilation-image c)))))

(define (image->datum i)
  (list 'image
        (list 'base (image-base i))
        (list 'entry (image-entry i))
        (list 'segments (image-segments i))
        (list 'symbols (image-symbols i))
        (list 'bytes (image-bytes i))))

;; ---------------------------------------------------------------------------
;; pipeline

(define (raise-if-diags! diags)
  (when (pair? diags)
    (raise-diagnostics! diags)))

(struct compiled-rt-world-set
  (source module-path entry-function core final asm world plan)
  #:transparent)

(define (non-empty-section? s)
  (pair? (section-items s)))

(define (rt-core-has-image-init? core)
  (for/or ([f (in-list (core-module-funs core))])
    (eq? (core-fun-label f) '#%image-init)))

(define (find-by-key alist key)
  (define p (findf (lambda (x) (equal? (car x) key)) alist))
  (and p (cdr p)))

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

(define (rt-exports analysis final frame-map)
  (define funs
    (for/list ([f (in-list (core-module-funs final))])
      (cons (core-fun-label f) f)))
  (define globals
    (for/list ([g (in-list (core-module-globals final))])
      (cons (core-global-label g) g)))
  (define seen (make-hash))
  (define out-rev '())
  (define (add! label export)
    (define key (format "~s" (link-label->chain label)))
    (unless (hash-has-key? seen key)
      (hash-set! seen key #t)
      (set! out-rev (cons export out-rev))))
  (for ([mod (in-list (rt-program-analysis-modules analysis))])
    (define module-analysis (cadr mod))
    (define decls (tagged-field module-analysis 'declarations))
    (for ([e (in-list (rt-declarations-exports decls))]
          #:when (eq? (export-decl-space e) 'value))
      (define key (export-decl-key e))
      (define fd (decl-fun decls key))
      (define gd (decl-global decls key))
      (cond
        [fd
         (define label (fun-decl-label fd))
         (define fun (find-by-key funs label))
         (define layout (frame-map-layout frame-map label))
         (when (and fun layout)
           (add! label (rt-code-export label fun layout)))]
        [gd
         (define label (global-decl-label gd))
         (define global (find-by-key globals label))
         (when global
           (define t (core-global-type global))
           (define size (if (type-aggregate? t) (type-size t) (type-width t)))
           (add! label (make-data-export label size (type-align t))))]
        [else (void)])))
  (reverse out-rev))

(define (add-composition-export exports export)
  (define key (format "~s" (link-label->chain (export-symbol export))))
  (if (for/or ([e (in-list exports)])
        (equal? key (format "~s" (link-label->chain (export-symbol e)))))
      exports
      (append exports (list export))))

(define (rt-composition-exports exports final frame-map entry-label)
  (define entry-fun
    (findf (lambda (f) (equal? (core-fun-label f) entry-label))
           (core-module-funs final)))
  (define entry-layout
    (and entry-fun (frame-map-layout frame-map entry-label)))
  (unless (and entry-fun entry-layout)
    (raise-arguments-error 'driver
                           "entry function has no frame layout for export"
                           "entry" entry-label))
  (define boot-export
    (make-code-export 'boot
                      (make-code-abi 24 24 '()
                                     (make-code-ret 'void))))
  (define entry-export
    (rt-code-export entry-label entry-fun entry-layout))
  (define init-export
    (make-data-export 'init-desc rt-init-desc-size 8))
  (define context-export
    (make-data-export 'world-context rt-context-size 16))
  (foldl (lambda (e acc) (add-composition-export acc e))
         exports
         (list boot-export entry-export init-export context-export)))

(define (build-rt-world-set program entry-mod-info source
                            #:image-init? [image-init? #t]
                            #:scope-world [scope-world (make-scope-world)])
  (define-values (analysis diags)
    (analyze-rt-program program entry-mod-info
                        #:image-init? image-init?
                        #:scope-world scope-world))
  (raise-if-diags! diags)
  (define core-module (rt-program-analysis-core-module analysis))
  (define entry-path (rt-program-analysis-entry-path analysis))
  (define entry-function (rt-program-analysis-entry-function analysis))
  (define entry-label (entry-function-label entry-function))
  (define-values (backend-result backend-diags)
    (run-backend-module-flow/profile rt-profile core-module))
  (raise-if-diags! backend-diags)
  (define rt-final (flow-result-ref backend-result 'final-module))
  (define rt-fm (flow-result-ref backend-result 'frame-map))
  (define rt-asm (flow-result-ref backend-result 'asm))
  (define image-entry-label
    (if (and image-init? (rt-core-has-image-init? core-module))
        '#%image-init
        entry-label))
  (define init-code (rt-world-init-code-items #:halt-label 'halt))
  (define init-desc
    (world-init-desc-items #:entry-world 'rt
                           #:entry-label image-entry-label
                           #:halt-label 'halt))
  (define boot-section
    (make-section
     'boot 'code 4
     (append (rt-boot-items image-entry-label 'halt #:boot-label 'boot)
             init-code)))
  (define sections
    (filter
     non-empty-section?
     (append
      (list boot-section
            (make-section 'rt-text 'code 4 (asm-items rt-asm))
            (make-section 'rt-data 'data 8 (emit-module-globals rt-final))
            (make-section 'rt-rodata 'data 8
                          (emit-module-metadata/profile
                           rt-profile rt-final rt-fm)))
      (list (make-section 'boundary-rodata 'data 8 init-desc))
      (rt-boot-data-sections))))
  (define module-exports (rt-exports analysis rt-final rt-fm))
  (define exports
    (rt-composition-exports module-exports rt-final rt-fm image-entry-label))
  (define world (make-world-artifact 'rt sections exports '()))
  (define plan
    (make-image-plan
     '(rt)
     (make-image-ref 'rt 'boot)
     (make-image-ref 'rt image-entry-label)
     (make-image-ref 'rt 'init-desc)
     (make-image-ref 'rt 'world-context)
     (for/list ([s (in-list sections)])
       (list 'rt (section-name s)))))
  (compiled-rt-world-set source entry-path entry-function core-module
                         rt-final rt-asm world plan))

(define (link-rt-world-set ws #:base [base default-image-base])
  (compose-image (list (compiled-rt-world-set-world ws))
                 (compiled-rt-world-set-plan ws)
                 #:base base))

(define (compile-expanded-program program entry-mod-info source
                                  #:base [base default-image-base]
                                  #:image-init? [image-init? #t]
                                  #:scope-world [scope-world (make-scope-world)])
  (define ws (build-rt-world-set program entry-mod-info source
                                 #:image-init? image-init?
                                 #:scope-world scope-world))
  (define image (link-rt-world-set ws #:base base))
  (make-compilation source
                    (compiled-rt-world-set-module-path ws)
                    (compiled-rt-world-set-entry-function ws)
                    (compiled-rt-world-set-core ws)
                    (compiled-rt-world-set-final ws)
                    (compiled-rt-world-set-asm ws)
                    image))

(define (load-module-form dep)
  (define-values (module-stx _deps _entry-module)
    (read-module-file (module-path->file-path dep)))
  module-stx)

(define (compile-rt-file path
                         #:base [base default-image-base]
                         #:image-init? [image-init? #t])
  (with-diagnostic-boundary
   (lambda ()
     (define-values (modules entry-module)
       (read-program-file path))
     (define scope-world (make-scope-world))
     (define program (expand-program modules
                                     #:load-module load-module-form
                                     #:scope-world scope-world))
     (compile-expanded-program program entry-module path
                               #:base base
                               #:image-init? image-init?
                               #:scope-world scope-world))))

(define (compile-rt-source source [name '<source>]
                           #:module-path [module-path #f]
                           #:base [base default-image-base]
                           #:image-init? [image-init? #t])
  (with-diagnostic-boundary
   (lambda ()
     (define modules
       (read-program-string source name #:module-path module-path))
     (define scope-world (make-scope-world))
     (define program (expand-program modules
                                     #:load-module load-module-form
                                     #:scope-world scope-world))
     (compile-expanded-program program #f name
                               #:base base
                               #:image-init? image-init?
                               #:scope-world scope-world))))

(define (compile-rt-file-world path
                               #:image-init? [image-init? #t])
  (with-diagnostic-boundary
   (lambda ()
     (define-values (modules entry-module)
       (read-program-file path))
     (define scope-world (make-scope-world))
     (define program (expand-program modules
                                     #:load-module load-module-form
                                     #:scope-world scope-world))
     (define ws (build-rt-world-set program entry-module path
                                    #:image-init? image-init?
                                    #:scope-world scope-world))
     (compiled-rt-world-set-world ws))))

(define (compile-rt-source-world source [name '<source>]
                                 #:module-path [module-path #f]
                                 #:image-init? [image-init? #t])
  (with-diagnostic-boundary
   (lambda ()
     (define modules
       (read-program-string source name #:module-path module-path))
     (define scope-world (make-scope-world))
     (define program (expand-program modules
                                     #:load-module load-module-form
                                     #:scope-world scope-world))
     (define ws (build-rt-world-set program #f name
                                    #:image-init? image-init?
                                    #:scope-world scope-world))
     (compiled-rt-world-set-world ws))))

;; ---------------------------------------------------------------------------
;; output

(define (default-output-path input-path)
  (path-replace-extension input-path (string->path ".bin")))

(define (write-image! image path)
  (call-with-output-file path
    #:exists 'replace
    (lambda (out) (write-bytes (image->bytes image) out))))
