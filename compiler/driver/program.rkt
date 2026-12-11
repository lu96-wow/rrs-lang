#lang racket/base

;; Program entry for the 0019 front end.
;;
;; Adds the historical runtime auto-linking policy:
;;   rt.mem + rt are always linked;
;;   alloc is linked when a literal (require alloc) is present;
;;   rt.boot asm is linked when a literal (bind-rt-entry …) is present.

(provide (struct-out program-compilation)
         compile-program
         compile-program-files
         read-program-files)

(require racket/list
         racket/port
         racket/runtime-path
         "../syntax/api.rkt"
         "../common/api.rkt"
         "../modules/api.rkt"
         "../backend/api.rkt"
         "expand-program.rkt"
         "analyze-program.rkt"
         "image.rkt")

(struct program-compilation (result modules) #:transparent)

(define-runtime-path runtime-rt "../../runtime/rt/rt.rt")
(define-runtime-path runtime-mem "../../runtime/rt/mem.rt")
(define-runtime-path runtime-alloc "../../runtime/alloc/alloc.rt")
(define-runtime-path runtime-boot "../../runtime/rt/boot.asm")

(define (read-syntax-file path)
  (define text (call-with-input-file path port->string))
  (read-syntax-string text))

(define (read-program-files paths)
  (append* (for/list ([p (in-list paths)]) (read-syntax-file p))))

(define (form-datum form) (stx->datum form))

(define (requires-path? forms path)
  (for/or ([form (in-list forms)])
    (for/or ([spec (in-list (module-form-require-specs (form-datum form)))])
      (memq path (require-spec-paths spec)))))

(define (form-has-bind-rt-entry? form)
  (for/or ([d (in-list (module-form-body (form-datum form)))])
    (and (pair? d) (eq? (car d) 'bind-rt-entry))))

(define (link-runtime forms)
  (define runtime
    (append
     (read-syntax-file runtime-mem)
     (read-syntax-file runtime-rt)
     (if (requires-path? forms 'alloc) (read-syntax-file runtime-alloc) '())
     (if (for/or ([f (in-list forms)]) (form-has-bind-rt-entry? f))
         (read-syntax-file runtime-boot)
         '())))
  (define paths (for/list ([f (in-list forms)]) (module-form-path (form-datum f))))
  (for ([p (in-list '(rt rt.mem alloc rt.boot))])
    (when (memq p paths)
      (error 'modules "user module path `~a` collides with the runtime library" p)))
  (append runtime forms))

(define (compile-program forms0 [params (default-image-params)])
  (define forms (link-runtime forms0))
  (define pe (expand-program forms))
  (define pa (analyze-program pe))
  (program-compilation (compile-image pa params) forms))

(define (compile-program-files paths [params (default-image-params)])
  (compile-program (read-program-files (if (path? paths) (list paths) paths)) params))
