#lang racket/base

;; Scheme-side consumption of rt-interface: export resolution and init order.
;; Only raw binding identity/ABI is resolved here; no conversion/GC semantics.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/list
         racket/vector
         "../../../compiler/common/api.rkt"
         "../../../compiler/driver.rkt"
         "../../../compiler/lang/rt/declarations.rkt"
         "../../../compiler/lang/rt/interface.rkt"
         "../../../compiler/lang/rt/interface-io.rkt"
         "../../lang/scheme/rt-import.rkt")

(define source
  "(module (base) rt
     (define (s64 g) 10)
     (define (add (s64 x) (bool y)) s64 (return (+ x 1)))
     (provide (rename-out (add plus)) g))
   (module (app) rt
     (require (base))
     (define (main) s64 (return (plus 1 #true)))
     (provide main)
     (entry main))")

(define iface
  (compile-rt-source/interface source '<scheme-rt-import-test>
                               #:entry '(app)))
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
(check-equal? (binding-id-symbol (scheme-rt-function-binding-binding-id plus)) 'add)
(define fn (scheme-rt-function-binding-function plus))
(check-equal? (rt-interface-function-link-label fn)
              "rt_fn_rel_base__runtime__add")
(check-equal? (vector-length (rt-interface-function-params fn)) 2)

(define g (scheme-rt-import-lookup index '(base) 'g))
(check-true (scheme-rt-global-binding? g))
(check-equal? (binding-id-symbol (scheme-rt-global-binding-binding-id g)) 'g)
(check-equal? (rt-interface-global-section (scheme-rt-global-binding-global g))
              'data)

(define main (scheme-rt-import-lookup index '(app) 'main))
(check-equal? (binding-id-symbol (scheme-rt-function-binding-binding-id main))
              'main)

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
              '(((base) "rt_module_init_rel_base")
                ((app) "rt_module_init_rel_app")))

(printf "tests/lang/scheme-rt-import: ok\n")
