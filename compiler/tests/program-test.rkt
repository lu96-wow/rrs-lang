#lang racket/base

(require rackunit
         racket/list
         "../syntax/api.rkt"
         "../common/api.rkt"
         "../driver/program.rkt"
         "../driver/image.rkt")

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

(printf "program-test: ok, image=~a bytes, entry=#x~x\n"
        (bytes-length (image-result-image r))
        (image-result-entry r))
