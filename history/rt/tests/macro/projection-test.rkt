#lang racket/base

;; tests/macro/projection-test.rkt — macro projection is exact, not a guess.
;;
;; The macro frontend owns only macro/phase names.  A bare name that is not a
;; macro is simply absent from the projection; it is not "deferred".

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../compiler/common/api.rkt"
         "../../compiler/common/module-spec.rkt"
         "../../compiler/macro/model.rkt"
         "../../compiler/macro/protocol-projection.rkt"
         "../../compiler/macro/binding.rkt"
         "../../compiler/macro/interface.rkt"
         "../../compiler/common/diagnostic.rkt")

(define (mh path name [phase phase-runtime])
  (make-module-hname 'macro path phase name name))

(define lib-exports
  (list (macro-export 'm 'transformer (mh 'lib 'm) phase-runtime 'defined)
        (macro-export 'q 'transformer (mh 'lib 'q) phase-runtime 'defined)
        (macro-export 'p 'phase-value (mh 'lib 'p phase-syntax) phase-syntax 'defined)))

(define lib-iface
  (assemble-macro-interface 'lib 'rt lib-exports '()))

(define (imports-of spec [phase phase-runtime])
  (macro-require-projection (parse-require-spec spec)
                            (macro-interface-exports lib-iface)
                            phase 'lib))

(define (provide-exports specs phase defs imports)
  (let-values ([(exports diags) (macro-provide-projection specs phase defs imports)])
    exports))

(define (provide-diags specs phase defs imports)
  (let-values ([(exports diags) (macro-provide-projection specs phase defs imports)])
    diags))

(define scope-ids '(1 2))

(define defs
  (list (macro-binding 'transformer phase-runtime (mh 'app 'm) 'm scope-ids 1 'source #f)
        (macro-binding 'phase-value phase-syntax (mh 'app 'p phase-syntax) 'p scope-ids 2 'source #f)))

(define imports
  (list (macro-binding 'transformer phase-runtime (mh 'lib 'q) 'q scope-ids 3 'imported 'lib)))

;; ---------------------------------------------------------------------------
;; require projection

(check-equal?
 (call-with-values (lambda () (imports-of '(only-in lib m))) list)
 (list (list (macro-import 'm 'transformer (mh 'lib 'm) phase-runtime 'lib))
       '()))

;; a bare non-macro name is absent, not an error
(check-equal?
 (call-with-values (lambda () (imports-of '(only-in lib missing))) list)
 (list '() '()))

;; an explicit macro selector is validated
(check-equal?
 (map diagnostic-msg
      (cadr (call-with-values (lambda () (imports-of '(only-in lib (macro missing)))) list)))
 '("no such macro export: missing"))

;; a value selector is not part of the macro projection
(check-equal?
 (call-with-values (lambda () (imports-of '(only-in lib (value v)))) list)
 (list '() '()))

;; rename/prefix operate only on macro entries
(check-equal?
 (map macro-import->datum
      (car (call-with-values (lambda () (imports-of '(rename-in lib [m mm]))) list)))
 '((macro-import mm transformer (module-ref lib runtime m) runtime lib)))

(check-equal?
 (map macro-import->datum
      (car (call-with-values (lambda () (imports-of '(prefix-in p: (only-in lib m)))) list)))
 '((macro-import p:m transformer (module-ref lib runtime m) runtime lib)))

;; phase 1 macro exists; at phase 0 a bare name is simply absent
(check-equal?
 (call-with-values (lambda () (imports-of '(only-in lib p) phase-runtime)) list)
 (list '() '()))

(check-equal?
 (map macro-import->datum
      (car (call-with-values (lambda () (imports-of '(only-in lib p) phase-syntax)) list)))
 '((macro-import p phase-value (module-ref lib syntax p) syntax lib)))

;; explicit selector at the wrong phase is an error
(check-equal?
 (map diagnostic-msg
      (cadr (call-with-values (lambda () (imports-of '(only-in lib (macro p)) phase-runtime)) list)))
 '("phase mismatch for macro p: expected runtime, got syntax"))

;; (for-syntax ...) raises the projection phase of its spec.
(check-equal?
 (map macro-import->datum
      (car (call-with-values
            (lambda () (imports-of '(for-syntax (only-in lib p)) phase-runtime))
            list)))
 '((macro-import p phase-value (module-ref lib syntax p) syntax lib)))

;; ---------------------------------------------------------------------------
;; provide projection

(check-equal?
 (map macro-export->datum
      (provide-exports (parse-provide-form
                        (datum->syntax #f '(provide m p missing)))
                       phase-runtime defs imports))
 '((macro-export m transformer (module-ref app runtime m) runtime defined)))

(check-equal?
 (map macro-export->datum
      (provide-exports (parse-provide-form
                        (datum->syntax #f '(provide m p missing)))
                       phase-syntax defs imports))
 '((macro-export p phase-value (module-ref app syntax p) syntax defined)))

;; A for-syntax provide spec raises the export phase.
(check-equal?
 (map macro-export->datum
      (provide-exports (parse-provide-form
                        (datum->syntax #f '(provide (for-syntax p))))
                       phase-runtime defs imports))
 '((macro-export p phase-value (module-ref app syntax p) syntax defined)))

(check-equal?
 (map diagnostic-msg
      (provide-diags (parse-provide-form
                         (datum->syntax #f '(provide (macro missing))))
                        phase-runtime defs imports))
 '("undefined macro export: missing"))

(check-equal?
 (provide-exports (parse-provide-form
                   (datum->syntax #f '(provide (value v))))
                  phase-runtime defs imports)
 '())

(check-equal?
 (map macro-export->datum
      (provide-exports (parse-provide-form
                        (datum->syntax #f '(provide (all-defined-out))))
                       phase-runtime defs imports))
 '((macro-export m transformer (module-ref app runtime m) runtime defined)))

(check-equal?
 (map macro-export->datum
      (provide-exports (parse-provide-form
                        (datum->syntax #f '(provide (all-from-out lib))))
                       phase-runtime defs imports))
 '((macro-export q transformer (module-ref lib runtime q) runtime imported)))

(check-equal?
 (map macro-export->datum
      (provide-exports (parse-provide-form
                        (datum->syntax #f '(provide (rename-out [m mm]))))
                       phase-runtime defs imports))
 '((macro-export mm transformer (module-ref app runtime m) runtime defined)))

(check-equal?
 (map macro-export->datum
      (provide-exports (parse-provide-form
                        (datum->syntax #f '(provide (prefix-out p: m))))
                       phase-runtime defs imports))
 '((macro-export p:m transformer (module-ref app runtime m) runtime defined)))

(check-equal?
 (map macro-export->datum
      (provide-exports (parse-provide-form
                        (datum->syntax #f '(provide (except-out (all-defined-out) m))))
                       phase-runtime defs imports))
 '())

;; Excluding a non-macro space does not remove a macro with the same name.
(check-equal?
 (map macro-export->datum
      (provide-exports (parse-provide-form
                        (datum->syntax #f '(provide (except-out
                                                     (all-defined-out)
                                                     (value m)))))
                       phase-runtime defs imports))
 '((macro-export m transformer (module-ref app runtime m) runtime defined)))

;; ---------------------------------------------------------------------------
;; data shapes are printable and macro-only

(check-equal?
 (macro-protocol->datum
  (macro-protocol
   (list (macro-require (datum->syntax #f '(require (only-in lib m)))
                        '(lib) 'source #f
                        (list (macro-import 'm 'transformer (mh 'lib 'm) phase-runtime 'lib))))
   (list (macro-provide (datum->syntax #f '(provide m)) 'source #f
                        (list (macro-export 'm 'transformer (mh 'app 'm) phase-runtime 'defined))))))
 '(macro-protocol
   ((macro-require (require (only-in lib m)) (lib) source #f
                   ((macro-import m transformer (module-ref lib runtime m) runtime lib))))
   ((macro-provide (provide m) source #f
                   ((macro-export m transformer (module-ref app runtime m) runtime defined))))))



;; ---------------------------------------------------------------------------
;; macro-only identity + interface

(define mbase (scope-set-add empty-scope-set (new-scope (make-scope-world) 'module)))
(define mid (stx 'm mbase #f (hash)))
(define-values (mdefs mtable)
  (assign-macro-identities
   (list (macro-def-req 'transformer phase-runtime mid 1 'source))
   'app (scope-set-ids mbase)))

(check-equal? (map macro-binding->datum mdefs)
              `((macro-binding transformer runtime (module-ref app runtime m) m
                              ,(scope-set-ids mbase) 1 source #f)))

(define mreq
  (parse-macro-require-form
   (datum->syntax #f '(require (only-in lib m))) phase-runtime 'source #f 2))

(check-equal?
 (let-values ([(result diags)
               (resolve-macro-imports (list mreq) (hash 'lib lib-iface) '()
                                      (scope-set-ids mbase))])
   (list (map macro-import->datum (macro-require-result-imports result))
         (map macro-binding->datum (macro-require-result-bindings result))
         (map macro-binding->datum (macro-require-result-effective-defs result))
         diags))
 (list '((macro-import m transformer (module-ref lib runtime m) runtime lib))
       `((macro-binding transformer runtime (module-ref lib runtime m) m
                        ,(scope-set-ids mbase) 2 imported lib))
       '()
       '()))

(define mprovide
  (parse-macro-provide-form
   (datum->syntax #f '(provide m p missing)) phase-runtime 'source #f 3))

(check-equal?
 (let-values ([(exports diags)
               (resolve-macro-provides (list mprovide) mdefs imports)])
   (list (map macro-export->datum exports) diags))
 (list '((macro-export m transformer (module-ref app runtime m) runtime defined))
       '()))

(check-equal?
 (let-values ([(exports diags)
               (resolve-macro-provides
                (list (parse-macro-provide-form
                       (datum->syntax #f '(provide (macro missing)))
                       phase-runtime 'source #f 4))
                mdefs imports)])
   (map diagnostic-msg diags))
 '("undefined macro export: missing"))

(printf "tests/macro/projection: ok\n")
