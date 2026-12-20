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
         "../../compiler/boundary/manifest.rkt"
         "../../compiler/runtime-sources.rkt")

(define-runtime-path here ".")
(define rebuild-root (simplify-path (build-path here 'up 'up 'up)))

(define (rebuild-file . parts)
  (apply build-path rebuild-root parts))

(define runtime-files (runtime-module-paths rebuild-root))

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
