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
         "../compiler/runtime-helpers.rkt"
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
(define state-entries (state-runtime-helper-entries))
(check-equal? (length state-entries) 6)
(define combined-manifest
  (make-scheme-boundary-manifest
   (append (scheme-runtime-helper-entries) state-entries)))
(define diags (boundary-manifest-diagnostics combined-manifest exports))
(check-equal? diags '()
              (format "runtime helper manifest vs rt exports: ~a"
                      (map diagnostic-msg diags)))

;; Every state helper manifest row is referenced by state/compiler lowering.
(define state-compiler-dir (build-path rebuild-root "scheme" "state" "compiler"))
(define state-compiler-text
  (string-join
   (for/list ([f (in-list (directory-list state-compiler-dir #:build? #t))]
              #:when (and (file-exists? f)
                          (regexp-match? #rx"[.]rkt$" (path->string f))))
     (file->string f))
   "\n"))
(for ([e (in-list state-entries)])
  (define sym (list-ref (cadr (assq 'symbol (cdr e))) 0))
  (define fn (list-ref (cadr (assq 'symbol (cdr e))) 1))
  (define slash (string->symbol (format "~a/~a" sym fn)))
  (check-true (string-contains? state-compiler-text (format "'~a" slash))
              (format "state runtime helper manifest entry unused: ~a" slash)))

(printf "tests/state/runtime-abi-manifest: ok\n")
