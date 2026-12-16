#lang racket/base

;; Top-level scheme compile driver (v1 single runtime module).

(provide compile-scheme-file
         compile-scheme-source
         write-scheme-image!
         scheme-compilation?
         scheme-compilation-entry
         scheme-compilation-core-module
         scheme-compilation-final-module
         scheme-compilation-asm
         scheme-compilation-image)

(require racket/list
         "common/api.rkt"
         "common/error.rkt"
         "macro/api.rkt"
         "lang/scheme/api.rkt"
         "lang/scheme/program.rkt"
         "flow/api.rkt"
         "core/api.rkt")

(define (scheme-compilation? x) (tagged-list? x 'scheme-compilation))
(define (make-scheme-compilation source entry core final asm image)
  (list 'scheme-compilation
        (list 'source source)
        (list 'entry entry)
        (list 'core-module core)
        (list 'final-module final)
        (list 'asm asm)
        (list 'image image)))
(define (scheme-compilation-entry c) (tagged-field c 'entry))
(define (scheme-compilation-core-module c) (tagged-field c 'core-module))
(define (scheme-compilation-final-module c) (tagged-field c 'final-module))
(define (scheme-compilation-asm c) (tagged-field c 'asm))
(define (scheme-compilation-image c) (tagged-field c 'image))

(define (raise-if-diags! ds)
  (when (pair? ds) (raise-diagnostics! ds)))

(define (finish-compilation program entry-mod-info source
                            #:base [base default-image-base]
                            #:expected [expected #f]
                            #:scope-world [scope-world (make-scope-world)])
  (define-values (analysis diags)
    (analyze-scheme-program program entry-mod-info
                            #:scope-world scope-world))
  (raise-if-diags! diags)
  (define core (scheme-program-analysis-core-module analysis))
  (define entry-info (scheme-program-analysis-entry analysis))
  (define entry-label (s-entry-label entry-info))
  (define-values (backend diags2) (run-backend-module-flow core))
  (raise-if-diags! diags2)
  (define final (flow-result-ref backend 'final-module))
  (define fm (flow-result-ref backend 'frame-map))
  (define asm (flow-result-ref backend 'asm))
  (define code-items
    (append (scheme-boot-items entry-label 'scheme-halt #:expected expected)
            (asm-items asm)))
  (define data-items
    (append (scheme-boot-data-items)
            (emit-module-data final fm)))
  (define image (make-image code-items data-items #:base base))
  (make-scheme-compilation source entry-label core final asm image))

(define (compile-scheme-file path
                             #:base [base default-image-base]
                             #:expected [expected #f])
  (with-diagnostic-boundary
   (lambda ()
     (define-values (modules entry-module)
       (read-program-file path))
     (define scope-world (make-scope-world))
     (define program
       (expand-program modules #:scope-world scope-world))
     (finish-compilation program entry-module path
                         #:base base #:expected expected
                         #:scope-world scope-world))))

(define (compile-scheme-source source [name '<scheme>]
                               #:module-path [module-path #f]
                               #:base [base default-image-base]
                               #:expected [expected #f])
  (with-diagnostic-boundary
   (lambda ()
     (define modules
       (read-program-string source name #:module-path module-path))
     (define scope-world (make-scope-world))
     (define program
       (expand-program modules #:scope-world scope-world))
     (finish-compilation program #f name
                         #:base base #:expected expected
                         #:scope-world scope-world))))

(define (write-scheme-image! image path)
  (call-with-output-file path
    #:exists 'replace
    (lambda (out) (write-bytes (image->bytes image) out))))
