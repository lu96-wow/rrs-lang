#lang racket/base

;; Top-level rt compile driver.
;;
;; Single entry for the rt compilation pipeline (single- and multi-module):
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

(define (compile-expanded-program program entry-mod-info source
                                 #:base [base default-image-base]
                                 #:image-init? [image-init? #t]
                                 #:scope-world [scope-world (make-scope-world)])
  (define-values (program-analysis diags)
    (analyze-rt-program program entry-mod-info
                        #:image-init? image-init?
                        #:scope-world scope-world))
  (raise-if-diags! diags)
  (define core-module (rt-program-analysis-core-module program-analysis))
  (define entry-function
    (rt-program-analysis-entry-function program-analysis))
  (define entry-path
    (rt-program-analysis-entry-path program-analysis))

  (define-values (backend-result backend-diags)
    (run-backend-module-flow core-module))
  (raise-if-diags! backend-diags)
  (define final-module (flow-result-ref backend-result 'final-module))
  (define frame-map (flow-result-ref backend-result 'frame-map))
  (define module-asm (flow-result-ref backend-result 'asm))

  (define entry-label (entry-function-label entry-function))
  (define code-items
    (append (boot-items entry-label 'halt #:image-init? image-init?)
            (asm-items module-asm)))
  (define data-items
    (append (boot-data-items)
            (emit-module-data final-module frame-map)))
  (define image
    (make-image code-items data-items #:base base))

  (make-compilation source entry-path entry-function core-module
                    final-module module-asm image))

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

;; ---------------------------------------------------------------------------
;; output

(define (default-output-path input-path)
  (path-replace-extension input-path (string->path ".bin")))

(define (write-image! image path)
  (call-with-output-file path
    #:exists 'replace
    (lambda (out) (write-bytes (image->bytes image) out))))
