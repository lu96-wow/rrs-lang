#lang racket/base

;; tests/legacy/binding-test.rkt — assert the products of spec/binding/example.rkt.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         "../../common/api.rkt"
         "../../spec/legacy/binding.rkt"
         "../../spec/legacy/interface.rkt"
         "../../common/diagnostic.rkt"
         "../../common/error.rkt"
         "../../spec/binding/example.rkt")

;; ---------------------------------------------------------------------------
;; lib

(check-equal? (map binding-event->datum ex-lib-bindings)
              `((binding 0 macro (module-ref lib 0 inc) inc ,(scope-set-ids lib-base) 1 source #f)
                (binding 0 value (module-ref lib 0 base) base ,(scope-set-ids lib-base) 2 source #f)))

(check-equal? (defined-table->datum ex-lib-defined-table)
              `((base base ,(scope-set-ids lib-base))
                (inc inc ,(scope-set-ids lib-base))))

(check-equal? (map export-event->datum ex-lib-exports)
              '((export inc macro (module-ref lib 0 inc) 0 unknown unknown defined)
                (export base value (module-ref lib 0 base) 0 variable s64 defined)))

(check-equal? (module-interface->datum ex-lib-iface)
              '(interface lib rt
                 ((export inc macro (module-ref lib 0 inc) 0 unknown unknown defined)
                  (export base value (module-ref lib 0 base) 0 variable s64 defined))
                 ()))

;; ---------------------------------------------------------------------------
;; mid: re-export keeps the original identity, only the source path changes

(check-equal? (map binding-event->datum ex-mid-imports)
              `((binding 0 macro (module-ref lib 0 inc) inc ,(scope-set-ids mid-base) 1 imported lib)
                (binding 0 value (module-ref lib 0 base) base ,(scope-set-ids mid-base) 1 imported lib)))

(check-equal? (map export-event->datum ex-mid-exports)
              '((export inc macro (module-ref lib 0 inc) 0 unknown unknown imported)
                (export base value (module-ref lib 0 base) 0 unknown unknown imported)))

(check-equal? (module-interface->datum ex-mid-iface)
              `(interface mid rt
                 ((export inc macro (module-ref lib 0 inc) 0 unknown unknown imported)
                  (export base value (module-ref lib 0 base) 0 unknown unknown imported))
                 ((binding 0 macro (module-ref lib 0 inc) inc ,(scope-set-ids mid-base) 1 imported lib)
                  (binding 0 value (module-ref lib 0 base) base ,(scope-set-ids mid-base) 1 imported lib))))

;; ---------------------------------------------------------------------------
;; app: only the macro is imported; the value is local

(check-equal? (map binding-event->datum ex-app-imports)
              `((binding 0 macro (module-ref lib 0 inc) inc ,(scope-set-ids app-base) 1 imported mid)))

(check-equal? (map export-event->datum ex-app-exports)
              '((export n value (module-ref app 0 n) 0 variable s64 defined)))

(check-equal? (module-interface->datum ex-app-iface)
              `(interface app rt
                 ((export n value (module-ref app 0 n) 0 variable s64 defined))
                 ((binding 0 macro (module-ref lib 0 inc) inc ,(scope-set-ids app-base) 1 imported mid))))

;; ---------------------------------------------------------------------------
;; identity allocation

(check-equal? (defined-table->datum ex-generated-table)
              `((x.1 x ,(scope-set-ids (scope-set-add lib-base intro)))))
(check-equal? (map (lambda (e) (hname->datum (binding-event-hname e))) ex-generated-bindings)
              '((module-ref lib 0 x.1)))

;; ---------------------------------------------------------------------------
;; diagnostics: all of these used to be silent

(check-equal? (map diagnostic->datum ex-missing-diags)
              '((diagnostic provide "undefined export: nonexistent" nonexistent)))

(check-equal? (map diagnostic-msg ex-prelude-diags)
              '("cond is a prelude binding; prelude/core names are not module exports (MO4)"))

(check-equal? (map diagnostic-msg ex-unmatched-diags)
              '("no such export: nope"))

(check-equal? (map diagnostic-msg ex-conflict-diags)
              '("import for inc (macro space) conflicts with a local definition"))
(check-equal? (length ex-conflict-defs) 1)

(check-equal? ex-replace-diags '())
(check-equal? ex-replace-defs '())
(check-equal? (map binding-event->datum ex-replace-imports)
              `((binding 0 macro (module-ref lib 0 inc) inc ,(scope-set-ids conflict-base) 2 imported lib)
                (binding 0 value (module-ref lib 0 base) base ,(scope-set-ids conflict-base) 2 imported lib)))

;; a partial pass owns macro only: a value export is deferred, not an error
(check-equal? (call-with-values
               (lambda ()
                 (resolve-provides (list ex-app-provide-req)
                                   ex-app-effective-defs ex-app-imports
                                   empty-initial-env
                                   #:spaces '(macro)))
               list)
              '(() ()))

;; ---------------------------------------------------------------------------
;; diagnostics become a real exception only at the boundary

(check-exn exn:fail? (lambda () (raise-diagnostics! ex-missing-diags)))
(check-exn syntax-exn? (lambda () (raise-diagnostics! ex-missing-diags)))
(check-equal? (raise-diagnostics! '()) (void))

(printf "tests/legacy/binding: ok\n")
