#lang racket/base

;; Top-level rt compile driver.
;;
;; Single entry for the rt compilation pipeline (single- and multi-module):
;;
;;   source
;;     -> rt reader / loader
;;     -> macro frontend (expand-program; default macros from lang-lib modules)
;;     -> unified frontend program graph (rt entry selection + rt core)
;;     -> rt backend -> independent rt world artifact
;;     -> linker -> flat image
;;
;; rt-entry images use the same world-artifact/section/linker path as scheme
;; images.  The compiler-generated `__init`/`init-desc` route sets `entry-world
;; = rt`; boot establishes the rt fixed registers and `__init` initializes the
;; fixed rt stack/fake frame before dispatching to the rt entry or
;; `#%image-init` wrapper.
;;
;; Compilation results and every intermediate value remain printable s-exp.
;; Errors are raised only here (the driver boundary), from pass diagnostics.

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
         racket/path
         racket/port
         "common/api.rkt"
         "common/diagnostic.rkt"
         "common/error.rkt"
         "macro/api.rkt"
         "lang/rt/api.rkt"
         "flow/api.rkt"
         "core/api.rkt"
         "frontend/program.rkt"
         "rt-world.rkt")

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

;; image is already printable s-exp; keep a small view for dump callers.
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
  (source module-path entry-function core final asm world)
  #:transparent)

(define (non-empty-section? s)
  (pair? (section-items s)))

(define (rt-core-has-image-init? core)
  (for/or ([f (in-list (core-module-funs core))])
    (eq? (core-fun-label f) '#%image-init)))

(define (build-rt-world-set program entry-mod-info source
                            #:image-init? [image-init? #t]
                            #:scope-world [scope-world (make-scope-world)])
  (define-values (frontend diags)
    (analyze-frontend-program program entry-mod-info
                              #:image-init? image-init?
                              #:scope-world scope-world))
  (raise-if-diags! diags)
  (unless (eq? (frontend-program-entry-language frontend) 'rt)
    (raise-diagnostics!
     (list (make-diagnostic
            'driver
            "rt driver requires an rt entry module"
            (list 'entry-path (frontend-program-entry-path frontend)
                  'entry-language (frontend-program-entry-language frontend))))))
  (define core-module (frontend-program-rt-core frontend))
  (define entry-path (frontend-program-entry-path frontend))
  (define entry-label (frontend-program-entry-label frontend))
  (define entry-key
    (or (frontend-program-rt-entry-key frontend) entry-label))
  (define entry-function (make-entry-function entry-key entry-label))
  (define-values (rt-final rt-fm rt-asm rt-base-sections _rt-code-items)
    (compile-rt-core-to-world core-module #:strip-helpers? #f))
  (define image-entry-label
    (if (and image-init? (rt-core-has-image-init? core-module))
        '#%image-init
        entry-label))
  (define init-code (rt-world-init-code-items #:halt-label 'halt))
  (define init-desc
    (world-init-desc-items #:entry-world 'rt
                           #:entry-label image-entry-label
                           #:halt-label 'halt
                           #:scheme? #f))
  (define boot-section
    (make-section
     'boot 'code 4
     (append (scheme-boot-items image-entry-label 'halt #:boot-label 'boot)
             init-code)))
  (define boundary-section
    (make-section 'boundary-rodata 'data 8 init-desc))
  (define sections
    (filter
     non-empty-section?
     (append (list boot-section)
             rt-base-sections
             (list boundary-section)
             (rt-boot-data-sections))))
  (define world
    (make-world-artifact
     'rt sections
     (rt-abi-exports rt-final rt-fm
                     #:boundaries (frontend-program-rt-boundaries frontend))))
  (compiled-rt-world-set source entry-path entry-function core-module
                         rt-final rt-asm world))

(define (link-rt-world-set ws #:base [base default-image-base])
  (link-world-artifacts (list (compiled-rt-world-set-world ws))
                        #:base base
                        #:entry-label 'boot))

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

;; Dependencies introduced by macro expansion are loaded through the same
;; reader/loader path as source-level require forms.  The shared module-graph
;; path is already a canonical absolute s-exp module path at this boundary.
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

;; Independent rt-world artifact entry points (for offline linking/tests).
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
