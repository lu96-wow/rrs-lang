#lang racket/base

;; RT syntax conformance (QEMU runtime) checks.
;;
;; Every positive grammar-group fixture is compiled through the full rt
;; pipeline and executed under QEMU; stdout must match the checked-in
;; `.expected` transcript exactly.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/list
         racket/path
         racket/runtime-path
         "../../compiler/core/api.rkt"
         "../../compiler/driver/driver.rkt"
         "../../../tests/support/qemu.rkt")

(define-runtime-path here ".")

(define positive-entry-files
  '("positive/control/01-control.rt"
    "positive/control/02-let-scope.rt"
    "positive/control/03-cond.rt"
    "positive/control/04-asm.rt"
    "positive/control/04-asm-vars.rt"
    "positive/control/05-macros.rt"
    "positive/control/06-modules/app.rt"
    "positive/control/07-protocol/app.rt"
    "positive/control/08-asm-effects-result.rt"
    "positive/control/09-macro-const.rt"
    "positive/data/01-reader.rt"
    "positive/data/02-types-decls.rt"
    "positive/data/03-primitives.rt"
    "positive/data/04-aggregates.rt"
    "positive/data/05-nested-aggregates.rt"
    "positive/data/06-arrays.rt"
    "positive/data/07-pointers.rt"
    "positive/data/08-values-misc.rt"
    "positive/data/09-literal-edges.rt"
    "positive/data/10-type-forms.rt"))

(for ([rel (in-list positive-entry-files)])
  (define p (build-path here rel))
  (define expected (file->string (path-replace-extension p ".expected")))
  (define c (compile-rt-file p))
  (define-values (out err)
    (run-qemu-image (compilation-image c)
                    #:tag (path-replace-extension (path->string (file-name-from-path p))
                                                  "")))
  (check-equal? out expected
                (format "~a output mismatch (stderr: ~s)" rel err)))

(printf "tests/rt/syntax-qemu: ok\n")
