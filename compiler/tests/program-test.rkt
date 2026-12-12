#lang racket/base
(require rackunit racket/list "../frontend/api.rkt" "../typecheck/api.rkt" "../liveness/api.rkt" "../regalloc/api.rkt" "../asm-region/api.rkt" "../layout/api.rkt" "../backend/api.rkt" "../lang/rt/api.rkt" "../lang/asm/api.rkt" "../core/api.rkt" "../types/api.rkt" "../common/api.rkt" "../driver/api.rkt")






(define pc
  (compile-program-files (list "examples/rt/app.rt"
                               "examples/rt/lib.rt"
                               "examples/rt/uart-map.rt")))
(define r (program-compilation-result pc))
(check-true (bytes? (image-result-image r)))
(check-true (> (bytes-length (image-result-image r)) 0))
(check-true (integer? (image-result-entry r)))

(define paths
  (for/list ([f (in-list (program-compilation-modules pc))])
    (module-form-path (stx->datum f))))
(check-true (and (memq 'rt paths) #t))
(check-true (and (memq 'rt.mem paths) #t))
(check-true (and (memq 'rt.boot paths) #t))
(check-true (and (memq 'app paths) #t))
(check-true (and (memq 'lib paths) #t))

;; Value aggregates: struct/array constructors, by-value params, hidden-sret
;; returns, nested struct fields.  The example carries its own layout module.
(define vpc
  (compile-program-files (list "examples/rt/value-struct.rt")))
(define vr (program-compilation-result vpc))
(check-true (bytes? (image-result-image vr)))
(check-true (> (bytes-length (image-result-image vr)) 0))

(printf "program-test: ok, image=~a bytes, entry=#x~x\n"
        (bytes-length (image-result-image r))
        (image-result-entry r))
