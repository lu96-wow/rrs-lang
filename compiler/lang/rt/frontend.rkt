#lang racket/base

;; rt P1 frontend orchestration: declare -> parse -> check -> optimize.
;;
;; Storage/lower/backend stages are intentionally outside this facade for now.
;; All passes return structured diagnostics; this facade exposes both /diags
;; (values output diagnostics) and compatibility APIs that raise at boundary.

(provide compile-rt-declared
         compile-rt-declared/optimized
         compile-rt-macro-program
         compile-rt-macro-program/optimized
         compile-rt-source
         compile-rt-source/diags
         compile-rt-source/stages)

(require racket/list
         "../../common/api.rkt"
         "../../common/diagnostics.rkt"
         "../../macro/model.rkt"
         "../../macro/expand-program.rkt"
         (prefix-in rt-reader: "../../reader/rt.rkt")
         "declare.rkt"
         "parse.rkt"
         "check.rkt"
         "optimize.rkt"
         "diagnostic.rkt")

(define (compile-rt-declared/optimized declared)
  (define-values (raw pdiags) (parse-rt-program/raw declared))
  (if (not raw)
      (values #f pdiags)
      (let-values ([(typed cdiags) (check-rt-program raw declared)])
        (if (not typed)
            (values #f (append pdiags cdiags))
            (let-values ([(opt odiags) (optimize-rt-program typed declared)])
              (values opt (append pdiags cdiags odiags)))))))

(define (compile-rt-declared declared)
  (compile-rt-declared/optimized declared))

(define (compile-rt-macro-program/optimized modules [entry-path #f])
  (define-values (declared ddiags) (declare-rt-program modules entry-path))
  (if (not declared)
      (values #f ddiags)
      (let-values ([(typed diags) (compile-rt-declared/optimized declared)])
        (values typed (append ddiags diags)))))

(define (compile-rt-macro-program modules [entry-path #f])
  (compile-rt-macro-program/optimized modules entry-path))

(define (raise-if-diags who diags)
  (when (pair? diags)
    (raise-diagnostics! diags)))

(define (compile-rt-source/stages source [name '<rt>]
                                  #:entry [entry-path #f]
                                  #:default-paths [default-paths #f])
  ;; Returns (values declared optimized diags); declared is #f if an earlier
  ;; stage failed.  Useful to tests and later storage/lower passes.
  (with-handlers
      ([diagnostic-exn?
        (lambda (e) (values #f #f (diagnostic-exn-diagnostics e)))]
       [exn:fail?
        (lambda (e)
          (values #f #f
                  (list (make-diagnostic* 'rt 'rt-frontend
                                          (exn-message e)
                                          (origin 'rt-frontend 'exception #f)
                                          #f #f))))])
    (define forms
      (if default-paths
          (rt-reader:read-program-string source name #:default-paths default-paths)
          (rt-reader:read-program-string source name)))
    (define prog (expand-program forms))
    (define mods (macro-program-modules prog))
    (define-values (declared ddiags) (declare-rt-program mods entry-path))
    (if (not declared)
        (values #f #f ddiags)
        (let-values ([(typed diags) (compile-rt-declared/optimized declared)])
          (values declared typed (append ddiags diags))))))

(define (compile-rt-source/diags source [name '<rt>]
                                 #:entry [entry-path #f]
                                 #:default-paths [default-paths #f])
  (define-values (declared typed diags)
    (compile-rt-source/stages source name #:entry entry-path
                              #:default-paths default-paths))
  (values typed diags))

(define (compile-rt-source source [name '<rt>]
                           #:entry [entry-path #f]
                           #:default-paths [default-paths #f])
  (define-values (typed diags)
    (compile-rt-source/diags source name #:entry entry-path
                             #:default-paths default-paths))
  (raise-if-diags 'rt-frontend diags)
  typed)
