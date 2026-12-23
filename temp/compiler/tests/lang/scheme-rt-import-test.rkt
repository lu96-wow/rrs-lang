#lang racket/base

;; Scheme-side consumption of rt-interface: export resolution and init order.
;; Only raw binding identity/ABI is resolved here; no conversion/GC semantics.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/list
         racket/vector
         "../../common/api.rkt"
         "../../driver.rkt"
         "../../lang/rt/interface.rkt"
         "../../lang/rt/interface-io.rkt"
         "../../lang/scheme/rt-import.rkt")

(define source
  "(module (base) rt
     (define (s64 g) 10)
     (define (add (s64 x) (bool y)) s64 (return (+ x 1)))
     (provide (rename-out [add plus]) g))
   (module (app) rt
     (require (base))
     (define (main) s64 (return (plus 1 #t)))
     (provide main))")

(define-values (_image iface)
  (compile-rt-source/interface source '<scheme-rt-import-test>))
;; exercise file roundtrip on the scheme-consumer path too
(define tmp (make-temporary-file "scheme-rt-import-~a.bin"))
(define iface* (dynamic-wind
                 void
                 (lambda ()
                   (write-rt-interface iface tmp)
                   (read-rt-interface tmp))
                 (lambda () (when (file-exists? tmp) (delete-file tmp)))))

(define index (make-scheme-rt-import-index iface*))
(define plus
  (scheme-rt-import-lookup index '(base) 'plus))
(check-true (scheme-rt-function-binding? plus))
(check-equal? (scheme-rt-function-binding-export-name plus) 'plus)
(check-equal? (scheme-rt-function-binding-module-path plus) '(base))
(check-equal? (scheme-rt-function-binding-binding-id plus) 'base__add)
(define fn (scheme-rt-function-binding-function plus))
(check-equal? (rt-interface-function-link-label fn) 'rt_fn_base__add)
(check-equal? (vector-length (rt-interface-function-params fn)) 2)

(define g (scheme-rt-import-lookup index '(base) 'g))
(check-true (scheme-rt-global-binding? g))
(check-equal? (scheme-rt-global-binding-binding-id g) 'base__g)
(check-equal? (rt-interface-global-section (scheme-rt-global-binding-global g))
              'data)

(define main (scheme-rt-import-lookup index '(app) 'main))
(check-equal? (scheme-rt-function-binding-binding-id main) 'app__main)

;; missing module/export produce diagnostics
(check-exn exn:fail?
           (lambda () (scheme-rt-import-lookup index '(base) 'nope)))
(check-exn exn:fail?
           (lambda () (scheme-rt-import-lookup index '(missing) 'x)))

;; provider-first init order
(define init-order
  (for/list ([s (in-vector
                 (scheme-rt-import-init-order index '((app))))])
    (list (module-path->datum (scheme-rt-init-step-module-path s))
          (scheme-rt-init-step-init-label s))))
(check-equal? init-order
              '(((base) rt_fn_rt_module_init_base)
                ((app) rt_fn_rt_module_init_app)))

(printf "tests/lang/scheme-rt-import: ok\n")
