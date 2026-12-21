#lang racket/base

;; Layer S3 scheme state / boundary / layout facade tests.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/path
         racket/runtime-path
         (prefix-in ci: "../../core/info/api.rkt")
         (prefix-in ca: "../../core/artifact.rkt")
         "../../driver/session.rkt"
         (prefix-in sapi: "../../scheme/state/api.rkt"))

(define-runtime-path here ".")
(define rebuild-root (simplify-path (build-path here 'up 'up) #f))

;; ---------------------------------------------------------------------------
;; runtime source manifest

(define parts sapi:scheme-runtime-source-parts)
(define paths (sapi:scheme-runtime-source-paths rebuild-root))
(check-equal? (length parts) 19)
(check-equal? (length paths) (length parts))
(for ([p (in-list paths)])
  (check-true (file-exists? p) (format "missing runtime source ~a" p)))

;; ---------------------------------------------------------------------------
;; layout / frozen ABI

(define layout (sapi:scheme-abi-layout-typed))
(check-true (sapi:scheme-abi-layout? layout))
(check-equal? (sapi:scheme-abi-layout-constant layout 'world-context-size) 208)
(check-equal? (sapi:scheme-abi-layout-constant layout 'init-desc-size) 176)
(check-equal? (sapi:scheme-abi-layout-constant layout 'boundary-state-size) 64)
(check-true (pair? (sapi:scheme-abi-layout-blocks layout)))
(check-true (pair? (sapi:scheme-abi-layout-frozen-blocks layout)))
(check-equal? (sapi:scheme-abi-layout-rt-context-size layout) 208)
(check-equal? (sapi:scheme-abi-layout-rt-init-desc-size layout) 176)
(check-true (pair? (sapi:scheme-abi-layout-type-codes layout)))
(define table (sapi:scheme-layout-table-typed))
(check-equal? (sapi:scheme-layout-table-block-offset table 'boundary-state 'bs-ctx) 8)
(check-equal? (sapi:scheme-layout-table-constant table 'state-heap-from #f) 0)

;; ---------------------------------------------------------------------------
;; boundary manifest conversion + typed validation

(define typed-entry
  (sapi:scheme-boundary-entry '(rt.helper foo) '(fixnum) 'fixnum #f '(leaf)))
(define typed-manifest
  (sapi:scheme-boundary-manifest 1 (list typed-entry)))
(define legacy (sapi:scheme-typed-manifest->legacy typed-manifest))
(define back (sapi:scheme-boundary-manifest->typed legacy))
(check-equal? (sapi:scheme-boundary-manifest-entries back)
              (list typed-entry))
(check-equal? (sapi:scheme-boundary-manifest-link-abi back) 1)

(define export
  (ca:make-code-export
   (ci:make-label '(rt.helper foo))
   (ca:make-code-abi
    48 24
    (list (ca:make-code-abi-param 0 24 'raw 8 8))
    (ca:make-code-ret 'raw 8))))
(check-equal? (sapi:validate-scheme-boundary-manifest-typed
               typed-manifest (list export))
              '())

(define missing-diags
  (sapi:validate-scheme-boundary-manifest-typed
   (sapi:scheme-boundary-manifest
    1
    (list (sapi:scheme-boundary-entry '(rt.helper nope) '() 'raw #f '(leaf))))
   (list export)))
(check-true (pair? missing-diags))
(check-true (ormap (lambda (d) (eq? (ci:diagnostic-code d) 'missing-export))
                   missing-diags))

(define malformed-diags
  (sapi:validate-scheme-boundary-manifest-typed
   (sapi:scheme-boundary-manifest
    1
    (list (sapi:scheme-boundary-entry '(rt.helper foo)
                                      '(fixnum) 'fixnum #f '(may-gc?))))
   (list export)))
(check-true
 (ormap (lambda (d)
          (eq? (ci:diagnostic-code d) 'may-gc-requires-state-param))
        malformed-diags))

;; ---------------------------------------------------------------------------
;; helper manifest / boot descriptors

(define helpers (sapi:scheme-combined-helper-manifest))
(check-true (> (length helpers) 100))
(check-true (andmap sapi:scheme-runtime-helper-entry? helpers))
(define legacy-helpers (sapi:scheme-typed-manifest->legacy helpers))
(check-true (pair? legacy-helpers))

(define boot-items (sapi:scheme-boot-items '__scheme-start 'scheme-halt))
(check-true (pair? boot-items))
(define boot-sections (sapi:scheme-boot-data-sections))
(check-equal? (length boot-sections) 8)
(define init-desc-items
  (sapi:scheme-world-init-desc-items #:entry-label '__scheme-start))
(check-true (pair? init-desc-items))
(define boot-desc
  (sapi:default-scheme-world-boot-desc #:entry-label '__scheme-start))
(check-true (sapi:scheme-world-boot-desc? boot-desc))
(check-equal? (sapi:scheme-world-boot-desc-init-desc-size boot-desc) 176)
(check-equal? (sapi:scheme-world-boot-desc-world-context-size boot-desc) 208)

;; ---------------------------------------------------------------------------
;; metadata conversions

(define lm-typed
  (sapi:scheme-live-map->typed
   (list 'live-map
         (list 'frame-size 32)
         (list 'frame-layout '(f frame-layout))
         (list 'slots 4)
         (list 'live-mask (list 'bits 4 (list 1)))
         (list 'live-slots (list 1))
         (list 'point '(f sp 1))
         (list 'kind 'safepoint))))
(check-true (sapi:scheme-live-map-desc? lm-typed))
(check-equal? (sapi:scheme-live-map-desc-frame-size lm-typed) 32)
(check-equal? (sapi:scheme-live-map-desc-live-slots lm-typed) '(1))

(define cd-typed
  (sapi:scheme-code-desc->typed
   (list 'code-desc
         (list 'entry '(m main))
         (list 'name 'main)
         (list 'frame-size 32)
         (list 'frame-layout-label '((m main) frame-layout))
         (list 'n-param 0)
         (list 'n-env 0)
         (list 'arity-flags 0)
         (list 'required-arity 0)
         (list 'live-maps '())
         (list 'flags '()))))
(check-true (sapi:scheme-code-desc? cd-typed))
(check-equal? (sapi:scheme-code-desc-frame-size cd-typed) 32)

(define roots (sapi:scheme-global-roots->typed '(g1 g2)))
(check-true (sapi:scheme-global-roots? roots))
(check-equal? (sapi:scheme-global-roots-labels roots) '(g1 g2))

;; facet registration + state schemas/views are present
(define session (make-compile-session))
(sapi:register-scheme-state-facets! session)
(for ([facet '(scheme/boundary-manifest scheme/runtime-helpers
               scheme/abi-layout scheme/global-roots
               scheme/live-map scheme/code-desc scheme/case-desc)])
  (check-not-false (ci:store-schema (session-store session) facet)
                   (format "missing schema ~a" facet)))

(printf "tests/scheme/scheme-state: ok\n")
