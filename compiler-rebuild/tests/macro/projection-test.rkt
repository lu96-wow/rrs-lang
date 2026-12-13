#lang racket/base

;; tests/macro/projection-test.rkt — macro projection is exact, not a guess.
;;
;; The macro frontend owns only macro/phase-1 names.  A bare name that is not a
;; macro is simply absent from the projection; it is not "deferred".

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../common/api.rkt"
         "../../common/module-spec.rkt"
         "../../macro/model.rkt"
         "../../macro/protocol-projection.rkt"
         "../../macro/binding.rkt"
         "../../macro/interface.rkt"
         "../../common/diagnostic.rkt")

(define (mh path name)
  (make-module-hname 'macro path 0 name name))

(define lib-exports
  (list (macro-export 'm 'transformer (mh 'lib 'm) 0 'defined)
        (macro-export 'q 'transformer (mh 'lib 'q) 0 'defined)
        (macro-export 'p 'phase1-value (mh 'lib 'p) 1 'defined)))

(define lib-iface
  (assemble-macro-interface 'lib 'rt lib-exports '()))

(define (imports-of spec [phase 0])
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
  (list (macro-binding 'transformer 0 (mh 'app 'm) 'm scope-ids 1 'source #f)
        (macro-binding 'phase1-value 1 (mh 'app 'p) 'p scope-ids 2 'source #f)))

(define imports
  (list (macro-binding 'transformer 0 (mh 'lib 'q) 'q scope-ids 3 'imported 'lib)))

;; ---------------------------------------------------------------------------
;; require projection

(check-equal?
 (call-with-values (lambda () (imports-of '(only-in lib m))) list)
 (list (list (macro-import 'm 'transformer (mh 'lib 'm) 0 'lib))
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
 '((macro-import mm transformer (module-ref lib 0 m) 0 lib)))

(check-equal?
 (map macro-import->datum
      (car (call-with-values (lambda () (imports-of '(prefix-in p: (only-in lib m)))) list)))
 '((macro-import p:m transformer (module-ref lib 0 m) 0 lib)))

;; phase 1 macro exists; at phase 0 a bare name is simply absent
(check-equal?
 (call-with-values (lambda () (imports-of '(only-in lib p) 0)) list)
 (list '() '()))

(check-equal?
 (map macro-import->datum
      (car (call-with-values (lambda () (imports-of '(only-in lib p) 1)) list)))
 '((macro-import p phase1-value (module-ref lib 0 p) 1 lib)))

;; explicit selector at the wrong phase is an error
(check-equal?
 (map diagnostic-msg
      (cadr (call-with-values (lambda () (imports-of '(only-in lib (macro p)) 0)) list)))
 '("phase mismatch for macro p: expected 0, got 1"))

;; ---------------------------------------------------------------------------
;; provide projection

(check-equal?
 (map macro-export->datum
      (provide-exports (parse-provide-form
                        (datum->syntax #f '(provide m p missing)))
                       0 defs imports))
 '((macro-export m transformer (module-ref app 0 m) 0 defined)))

(check-equal?
 (map macro-export->datum
      (provide-exports (parse-provide-form
                        (datum->syntax #f '(provide m p missing)))
                       1 defs imports))
 '((macro-export p phase1-value (module-ref app 0 p) 1 defined)))

(check-equal?
 (map diagnostic-msg
      (provide-diags (parse-provide-form
                         (datum->syntax #f '(provide (macro missing))))
                        0 defs imports))
 '("undefined macro export: missing"))

(check-equal?
 (provide-exports (parse-provide-form
                   (datum->syntax #f '(provide (value v))))
                  0 defs imports)
 '())

(check-equal?
 (map macro-export->datum
      (provide-exports (parse-provide-form
                        (datum->syntax #f '(provide (all-defined-out))))
                       0 defs imports))
 '((macro-export m transformer (module-ref app 0 m) 0 defined)))

(check-equal?
 (map macro-export->datum
      (provide-exports (parse-provide-form
                        (datum->syntax #f '(provide (all-from-out lib))))
                       0 defs imports))
 '((macro-export q transformer (module-ref lib 0 q) 0 imported)))

(check-equal?
 (map macro-export->datum
      (provide-exports (parse-provide-form
                        (datum->syntax #f '(provide (rename-out [m mm]))))
                       0 defs imports))
 '((macro-export mm transformer (module-ref app 0 m) 0 defined)))

(check-equal?
 (map macro-export->datum
      (provide-exports (parse-provide-form
                        (datum->syntax #f '(provide (prefix-out p: m))))
                       0 defs imports))
 '((macro-export p:m transformer (module-ref app 0 m) 0 defined)))

(check-equal?
 (map macro-export->datum
      (provide-exports (parse-provide-form
                        (datum->syntax #f '(provide (except-out (all-defined-out) m))))
                       0 defs imports))
 '())

;; Excluding a non-macro space does not remove a macro with the same name.
(check-equal?
 (map macro-export->datum
      (provide-exports (parse-provide-form
                        (datum->syntax #f '(provide (except-out
                                                     (all-defined-out)
                                                     (value m)))))
                       0 defs imports))
 '((macro-export m transformer (module-ref app 0 m) 0 defined)))

;; ---------------------------------------------------------------------------
;; data shapes are printable and macro-only

(check-equal?
 (macro-protocol->datum
  (macro-protocol
   (list (macro-require (datum->syntax #f '(require (only-in lib m)))
                        '(lib) 0 'source #f
                        (list (macro-import 'm 'transformer (mh 'lib 'm) 0 'lib))))
   (list (macro-provide (datum->syntax #f '(provide m)) 0 'source #f
                        (list (macro-export 'm 'transformer (mh 'app 'm) 0 'defined))))))
 '(macro-protocol
   ((macro-require (require (only-in lib m)) (lib) 0 source #f
                   ((macro-import m transformer (module-ref lib 0 m) 0 lib))))
   ((macro-provide (provide m) 0 source #f
                   ((macro-export m transformer (module-ref app 0 m) 0 defined))))))



;; ---------------------------------------------------------------------------
;; macro-only identity + interface

(define mbase (scope-set-add empty-scope-set (new-scope 'module)))
(define mid (stx 'm mbase #f (hash)))
(define-values (mdefs mtable)
  (assign-macro-identities
   (list (macro-def-req 'transformer 0 mid 1 'source))
   'app (scope-set-ids mbase)))

(check-equal? (map macro-binding->datum mdefs)
              `((macro-binding transformer 0 (module-ref app 0 m) m
                              ,(scope-set-ids mbase) 1 source #f)))

(define mreq
  (parse-macro-require-form
   (datum->syntax #f '(require (only-in lib m))) 0 'source #f 2))

(check-equal?
 (let-values ([(result diags)
               (resolve-macro-imports (list mreq) (hash 'lib lib-iface) '()
                                      (scope-set-ids mbase))])
   (list (map macro-import->datum (macro-require-result-imports result))
         (map macro-binding->datum (macro-require-result-bindings result))
         (map macro-binding->datum (macro-require-result-effective-defs result))
         diags))
 (list '((macro-import m transformer (module-ref lib 0 m) 0 lib))
       `((macro-binding transformer 0 (module-ref lib 0 m) m
                        ,(scope-set-ids mbase) 2 imported lib))
       '()
       '()))

(define mprovide
  (parse-macro-provide-form
   (datum->syntax #f '(provide m p missing)) 0 'source #f 3))

(check-equal?
 (let-values ([(exports diags)
               (resolve-macro-provides (list mprovide) mdefs imports)])
   (list (map macro-export->datum exports) diags))
 (list '((macro-export m transformer (module-ref app 0 m) 0 defined))
       '()))

(check-equal?
 (let-values ([(exports diags)
               (resolve-macro-provides
                (list (parse-macro-provide-form
                       (datum->syntax #f '(provide (macro missing)))
                       0 'source #f 4))
                mdefs imports)])
   (map diagnostic-msg diags))
 '("undefined macro export: missing"))

(printf "tests/macro/projection: ok\n")
