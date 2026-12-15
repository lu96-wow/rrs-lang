#lang racket/base

;; Top-level rt compile driver.
;;
;; Single entry for the currently implemented single-module slice:
;;
;;   source
;;     -> rt reader / loader
;;     -> macro frontend (expand-program; default macros from lang-lib modules)
;;     -> rt frontend flow (declare/parse/check/storage/lower)
;;     -> backend module flow (verify/.../frame/emit)
;;     -> boot + emit-module-data + make-image
;;     -> flat image
;;
;; Compilation results and every intermediate value remain printable s-exp.
;; Errors are raised only here (the driver boundary), from pass diagnostics.

(provide compile-rt-file
         compile-rt-source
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
         "core/api.rkt")

(define (tagged? x tag) (and (pair? x) (eq? (car x) tag)))
(define (field x key) (cadr (assq key (cdr x))))

;; ---------------------------------------------------------------------------
;; compilation result

(define (compilation? x) (tagged? x 'compilation))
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
(define (compilation-source c) (field c 'source))
(define (compilation-module-path c) (field c 'module-path))
(define (compilation-entry-function c) (field c 'entry-function))
(define (compilation-core-module c) (field c 'core-module))
(define (compilation-final-module c) (field c 'final-module))
(define (compilation-asm c) (field c 'asm))
(define (compilation-image c) (field c 'image))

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

(define runtime-form-heads
  '(define-var define-fun define struct layout-struct))

(define (runtime-module? mm)
  (ormap (lambda (f)
           (and (pair? f) (memq (car f) runtime-form-heads) #t))
         (map stx->datum (module-syntax mm))))

(define (compile-expanded-program program entry-mod-info source
                                 #:base [base default-image-base]
                                 #:image-init? [image-init? #t])
  (define order (macro-program-source-order program))
  ;; Default syntax modules (and other macro-only modules) live in the macro
  ;; graph but are not runtime modules.  The current rt runtime slice still
  ;; accepts exactly one runtime module.
  (define runtime-paths
    (for/list ([p (in-list order)]
               #:when (let ([mm (program-module program p)])
                        (and mm (runtime-module? mm))))
      p))
  (define entry-path
    (cond
      [(entry-module? entry-mod-info) (entry-module-path entry-mod-info)]
      [(pair? runtime-paths) (car runtime-paths)]
      [(pair? order) (car order)]
      [else #f]))
  (unless (and entry-path (member entry-path order))
    (raise-diagnostics!
     (list (make-diagnostic 'driver
                            "no entry module found in program"
                            (list 'entry-module entry-mod-info
                                  'modules order)))))
  (unless (= 1 (length runtime-paths))
    (raise-diagnostics!
     (list (make-diagnostic
            'driver
            "multi-module value/type import projection is not wired yet"
            (list 'modules order 'runtime-modules runtime-paths)))))
  (define mm (program-module program entry-path))
  (unless mm
    (raise-diagnostics!
     (list (make-diagnostic 'driver
                            "entry module is missing from expanded program"
                            entry-path))))
  (define-values (analysis diags)
    (analyze-rt-module mm
                       #:entry-module (or entry-mod-info (entry-module entry-path))
                       #:image-init? image-init?))
  (raise-if-diags! diags)
  (define core-module (field analysis 'core-module))
  (define entry-function (field analysis 'entry-function))
  (unless entry-function
    (raise-diagnostics!
     (list (make-diagnostic 'driver
                            "entry module has no entry function"
                            entry-path))))

  (define-values (backend-result backend-diags)
    (run-backend-module-flow core-module))
  (raise-if-diags! backend-diags)
  (define final-module (flow-result-ref backend-result 'final-module))
  (define module-asm (flow-result-ref backend-result 'asm))

  (define entry-label (entry-function-label entry-function))
  (define code-items
    (append (boot-items entry-label 'halt #:image-init? image-init?)
            (asm-items module-asm)))
  (define data-items
    (append (boot-data-items)
            (emit-module-data final-module)))
  (define image
    (make-image code-items data-items #:base base))

  (make-compilation source entry-path entry-function core-module
                    final-module module-asm image))

(define (compile-rt-file path
                         #:base [base default-image-base]
                         #:image-init? [image-init? #t])
  (define-values (modules entry-module)
    (read-program-file path))
  (define program (expand-program modules))
  (compile-expanded-program program entry-module path
                            #:base base
                            #:image-init? image-init?))

(define (compile-rt-source source [name '<source>]
                           #:module-path [module-path #f]
                           #:base [base default-image-base]
                           #:image-init? [image-init? #t])
  (define modules
    (read-program-string source name #:module-path module-path))
  (define program (expand-program modules))
  (compile-expanded-program program #f name
                            #:base base
                            #:image-init? image-init?))

;; ---------------------------------------------------------------------------
;; output

(define (default-output-path input-path)
  (path-replace-extension input-path (string->path ".bin")))

(define (write-image! image path)
  (call-with-output-file path
    #:exists 'replace
    (lambda (out) (write-bytes (image->bytes image) out))))
