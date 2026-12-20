#lang racket/base

;; Runtime ABI vs scheme helper manifest test:
;;   Compile the migrated scheme runtime .rt modules through the rt frontend /
;;   backend to an rt world-artifact, then validate the scheme-owned runtime
;;   helper manifest against the resulting L1 code exports (args/ret/state-param).

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/path
         racket/string
         racket/runtime-path
         "../../../rt/compiler/common/api.rkt"
         "../../../rt/compiler/common/diagnostic.rkt"
         "../../../rt/compiler/common/error.rkt"
         "../../../rt/compiler/driver/driver.rkt"
         "../../../rt/compiler/core/api.rkt"
         "../../compiler/boundary/helpers.rkt"
         "../../compiler/boundary/manifest.rkt")

(define-runtime-path here ".")
(define rebuild-root (simplify-path (build-path here 'up 'up 'up)))

(define (rebuild-file . parts)
  (apply build-path rebuild-root parts))

(define runtime-files
  (list (rebuild-file "rt" "runtime" "mem.rt")
        (rebuild-file "rt" "runtime" "object.rt")
        (rebuild-file "rt" "runtime" "rt.rt")
        (rebuild-file "scheme" "state" "runtime" "state-abi.rt")
        (rebuild-file "scheme" "state" "runtime" "context.rt")
        (rebuild-file "scheme" "state" "runtime" "init.rt")
        (rebuild-file "scheme" "state" "runtime" "alloc.rt")
        (rebuild-file "scheme" "state" "runtime" "segment.rt")
        (rebuild-file "scheme" "runtime" "trap.rt")
        (rebuild-file "scheme" "state" "runtime" "gc.rt")
        (rebuild-file "scheme" "runtime" "numbers.rt")
        (rebuild-file "scheme" "runtime" "hash.rt")
        (rebuild-file "scheme" "runtime" "objects.rt")
        (rebuild-file "scheme" "state" "runtime" "world_init.rt")))

(define fixture-file (build-path here "runtime-rt-fixture.rt"))
(define source
  (string-append (file->string fixture-file)
                 "\n"
                 (string-join (map file->string runtime-files) "\n")
                 "\n"))

(define world
  (compile-rt-source-world source 'scheme-runtime-abi #:image-init? #f))
(check-equal? (world-artifact-world world) 'rt)
(define exports (world-artifact-exports world))
(define manifest (validate-scheme-runtime-helper-manifest))
(define diags (boundary-manifest-diagnostics manifest exports))
(check-equal? diags '()
              (format "runtime helper manifest vs rt exports: ~a"
                      (map diagnostic-msg diags)))

(printf "tests/state/runtime-abi-manifest: ok\n")
