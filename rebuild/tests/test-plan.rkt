#lang racket/base

;; Canonical test taxonomy for rebuild.
;;
;; Atomic groups are leaf test sets.  Aliases compose them into the architecture
;; change scopes used during day-to-day development; QEMU end-to-end suites are
;; kept in explicit functional groups so they are not run by default.

(provide atomic-groups
         group-aliases
         all-group-names
         resolve-groups
         resolve-group
         group-description
         format-group-list
         scope-groups-for
         scope-qemu-groups-for)

(require racket/list
         racket/string)

(define atomic-groups
  (list
   (list 'rt-common
         "RT common/diagnostic/sexp pure utilities"
         '("rt/tests/common/diagnostic-test.rkt"
           "rt/tests/common/sexp-test.rkt"))
   (list 'rt-frontend
         "RT frontend/macro/reader/module/optimizer/lowering"
         '("rt/tests/graph/module-graph-test.rkt"
           "rt/tests/macro/expansion-test.rkt"
           "rt/tests/macro/projection-test.rkt"
           "rt/tests/rt/aggregate-test.rkt"
           "rt/tests/rt/core-forms-test.rkt"
           "rt/tests/rt/fnptr-test.rkt"
           "rt/tests/rt/frontend-test.rkt"
           "rt/tests/rt/lower-test.rkt"
           "rt/tests/rt/macro-const-test.rkt"
           "rt/tests/rt/multi-module-test.rkt"
           "rt/tests/rt/optimize-test.rkt"
           "rt/tests/rt/reader-file-test.rkt"
           "rt/tests/rt/variadic-prim-test.rkt"))
   (list 'rt-syntax
         "RT full-language syntax fixtures and negative diagnostics"
         '("rt/tests/syntax/rt-syntax-test.rkt"))
   (list 'rt-backend
         "RT shared backend/flow/core IR/asm/relax/image/link/driver"
         '("rt/tests/core/asm-test.rkt"
           "rt/tests/core/backend-test.rkt"
           "rt/tests/core/dce-test.rkt"
           "rt/tests/core/frame-emit-test.rkt"
           "rt/tests/core/image-plan-test.rkt"
           "rt/tests/core/link-contract-test.rkt"
           "rt/tests/core/profile-test.rkt"
           "rt/tests/core/relax-test.rkt"
           "rt/tests/core/riscv-interface-test.rkt"
           "rt/tests/core/spill-plan-test.rkt"
           "rt/tests/core/tailcall-test.rkt"
           "rt/tests/driver/driver-test.rkt"
           "rt/tests/flow/flow-test.rkt"))
   (list 'scheme-frontend
         "Scheme reader/macro/prepare/frontend"
         '("scheme/tests/reader/reader-test.rkt"
           "scheme/tests/frontend/prepare-test.rkt"))
   (list 'scheme-syntax
         "Scheme surface-syntax reader/macro/compile/negative matrix"
         '("scheme/tests/syntax/syntax-frontend-test.rkt"))
   (list 'scheme-core
         "Scheme language core: architecture/lowering/L2 boundary"
         '("scheme/tests/architecture/layer-test.rkt"
           "scheme/tests/boundary/boundary-manifest-test.rkt"
           "scheme/tests/boundary/helper-manifest-test.rkt"
           "scheme/tests/lower/lower-test.rkt"))
   (list 'state-abi
         "Scheme layout/state ABI contracts (non-QEMU)"
         '("scheme/state/tests/layout-golden-test.rkt"
           "scheme/state/tests/runtime-abi-manifest-test.rkt"
           "scheme/state/tests/runtime-module-manifest-test.rkt"))
   (list 'scheme-backend
         "Scheme profile/emit and two-world driver composition (non-QEMU)"
         '("scheme/tests/backend/emit-test.rkt"
           "scheme/tests/backend/profile-test.rkt"
           "scheme/tests/driver/driver-test.rkt"))
   (list 'qemu-basic
         "QEMU basic language/syntax/values/TCO/function/module suites"
         '("scheme/tests/qemu/backend-qemu-test.rkt"
           "scheme/tests/qemu/constant-qemu-test.rkt"
           "scheme/tests/qemu/function-value-qemu-test.rkt"
           "scheme/tests/qemu/module-init-test.rkt"
           "scheme/tests/qemu/multi-module-test.rkt"
           "scheme/tests/qemu/number-hash-qemu-test.rkt"
           "scheme/tests/qemu/object-qemu-test.rkt"
           "scheme/tests/qemu/record-qemu-test.rkt"
           "scheme/tests/qemu/symbol-qemu-test.rkt"
           "scheme/tests/qemu/tco-qemu-test.rkt"))
   (list 'qemu-continuation
         "QEMU continuation/prompt/abort/callcc/dynamic-wind/snapshot suites"
         '("scheme/tests/qemu/continuation-qemu-test.rkt"))
   (list 'qemu-syntax
         "QEMU full-language syntax conformance (rt/scheme/boundary)"
         '("rt/tests/syntax/syntax-qemu-test.rkt"
           "scheme/tests/syntax/syntax-qemu-test.rkt"
           "scheme/tests/syntax/boundary-syntax-test.rkt"))
   (list 'qemu-runtime
         "QEMU scheme runtime/GC/state/boundary/cross-world suites"
         '("scheme/tests/driver/boundary-reloc-test.rkt"
           "scheme/tests/driver/cross-world-test.rkt"
           "scheme/state/tests/runtime-rt-qemu-test.rkt"
           "scheme/state/tests/runtime-rt-stress-qemu-test.rkt"
           "rt/tests/core/image-qemu-test.rkt"))))

(define group-aliases
  '((rt rt-common rt-frontend rt-syntax rt-backend)
    (syntax rt-syntax scheme-syntax)
    (language-core scheme-core state-abi)
    (backend rt-backend scheme-backend)
    (fast rt-common rt-frontend rt-backend rt-syntax
          scheme-frontend scheme-syntax scheme-core state-abi scheme-backend)
    (all rt-common rt-frontend rt-backend rt-syntax
         scheme-frontend scheme-syntax scheme-core state-abi scheme-backend
         qemu-basic qemu-continuation qemu-syntax qemu-runtime)))

(define (atomic-entry name)
  (findf (lambda (g) (eq? (car g) name)) atomic-groups))

(define (group-description name)
  (cond
    [(atomic-entry name) (cadr (atomic-entry name))]
    [(assq name group-aliases) (format "alias for ~a" (cdr (assq name group-aliases)))]
    [else #f]))

(define all-group-names
  (append (map car atomic-groups)
          (map car group-aliases)))

(define (resolve-group name [seen '()])
  (cond
    [(memq name seen)
     (raise-arguments-error 'test-plan "cyclic test group" "group" name)]
    [(atomic-entry name) (caddr (atomic-entry name))]
    [(assq name group-aliases)
     (append* (for/list ([g (in-list (cdr (assq name group-aliases)))])
                (resolve-group g (cons name seen))))]
    [else
     (raise-arguments-error 'test-plan "unknown test group" "group" name)]))

(define (dedup paths)
  (let loop ([rest paths] [seen (make-hash)] [out '()])
    (cond
      [(null? rest) (reverse out)]
      [(hash-has-key? seen (car rest)) (loop (cdr rest) seen out)]
      [else
       (hash-set! seen (car rest) #t)
       (loop (cdr rest) seen (cons (car rest) out))])))

(define (resolve-groups names)
  (dedup (append* (map resolve-group names))))

(define (format-group-list)
  (string-append
   "Atomic groups:\n"
   (apply string-append
          (for/list ([g (in-list atomic-groups)])
            (format "  ~a — ~a (~a tests)\n"
                    (car g) (cadr g) (length (caddr g)))))
   "Aliases:\n"
   (apply string-append
          (for/list ([a (in-list group-aliases)])
            (format "  ~a = ~a\n" (car a) (cdr a))))))

;; ---------------------------------------------------------------------------
;; change-scope routing (minimal fast groups; QEMU groups stay opt-in)

(define (path-prefix? p prefix)
  (and (>= (string-length p) (string-length prefix))
       (equal? (substring p 0 (string-length prefix)) prefix)))

(define (normalize-path p)
  (define p1 (string-replace p "\\" "/"))
  (define p2 (if (path-prefix? p1 "./") (substring p1 2) p1))
  (if (path-prefix? p2 "rebuild/") (substring p2 8) p2))

(define (path-in? p candidates)
  (ormap (lambda (c) (or (equal? p c) (path-prefix? p c))) candidates))

(define (file-containing-group rel)
  (for/first ([g (in-list atomic-groups)]
              #:when (member rel (caddr g)))
    (car g)))

(define qemu-group-names
  '(qemu-basic qemu-continuation qemu-syntax qemu-runtime))

(define (fast-file-containing-group rel)
  ;; QEMU groups are explicit opt-in; do not select them from fast routing.
  (for/first ([g (in-list atomic-groups)]
              #:when (and (not (memq (car g) qemu-group-names))
                          (member rel (caddr g))))
    (car g)))

(define (scope-groups-for paths)
  (append*
   (for/list ([raw (in-list paths)])
     (define p (normalize-path raw))
     (or
      (and (fast-file-containing-group p)
           (list (fast-file-containing-group p)))
      (cond
        [(path-in? p '("scheme/tests/qemu/"
                       "scheme/tests/driver/cross-world-test.rkt"
                       "scheme/tests/driver/boundary-reloc-test.rkt"
                       "scheme/tests/syntax/syntax-qemu-test.rkt"
                       "scheme/tests/syntax/boundary-syntax-test.rkt"
                       "rt/tests/core/image-qemu-test.rkt"
                       "rt/tests/syntax/syntax-qemu-test.rkt"))
         '()]
        [(path-in? p '("rt/compiler/common/")) '(rt-common)]
        [(path-in? p '("rt/frontend/" "rt/compiler/macro/" "rt/compiler/graph/"))
         '(rt-frontend)]
        [(path-in? p '("rt/compiler/flow/" "rt/compiler/core/" "rt/compiler/backend/"
                       "rt/compiler/driver/"))
         '(rt-backend)]
        [(path-in? p '("rt/runtime/")) '(rt-backend)]
        [(path-in? p '("rt/tests/syntax/")) '(rt-syntax)]
        [(path-in? p '("scheme/compiler/reader" "scheme/compiler/datum"
                       "scheme/compiler/check" "scheme/compiler/declare"
                       "scheme/compiler/parse" "scheme/compiler/frontend"
                       "scheme/compiler/mixed-reader" "scheme/compiler/program"))
         '(scheme-frontend)]
        [(path-in? p '("scheme/compiler/backend/")) '(scheme-backend)]
        [(path-in? p '("scheme/compiler/driver" "scheme/compiler/api"))
         '(scheme-backend)]
        [(path-in? p '("scheme/compiler/lower/" "scheme/compiler/boundary/"
                       "scheme/compiler/names.rkt" "scheme/compiler/objects.rkt"
                       "scheme/compiler/closure.rkt" "scheme/compiler/meta.rkt"))
         '(language-core)]
        [(path-in? p '("scheme/state/compiler/" "scheme/state/runtime/"
                       "scheme/runtime/"))
         '(language-core)]
        [(path-in? p '("scheme/tests/syntax/")) '(scheme-syntax)]
        [(path-prefix? p "scheme/tests/") '(fast)]
        [(path-prefix? p "rt/tests/") '(fast)]
        [else '()])))))

(define (scope-qemu-groups-for paths)
  (append*
   (for/list ([raw (in-list paths)])
     (define p (normalize-path raw))
     (cond
       [(path-in? p '("scheme/tests/qemu/continuation-qemu-test.rkt")) '(qemu-continuation)]
       [(path-in? p '("rt/tests/syntax/syntax-qemu-test.rkt"
                      "rt/tests/syntax/positive/"
                      "scheme/tests/syntax/syntax-qemu-test.rkt"
                      "scheme/tests/syntax/boundary-syntax-test.rkt"
                      "scheme/tests/syntax/syntax-frontend-test.rkt"))
        '(qemu-syntax)]
       [(path-in? p '("rt/frontend/"
                      "rt/compiler/macro/"
                      "scheme/compiler/reader" "scheme/compiler/datum"
                      "scheme/compiler/check" "scheme/compiler/declare"
                      "scheme/compiler/parse" "scheme/compiler/frontend"
                      "scheme/compiler/mixed-reader" "scheme/compiler/program"))
        '(qemu-syntax)]
       [(path-in? p '("scheme/tests/driver/cross-world-test.rkt"
                      "scheme/tests/driver/boundary-reloc-test.rkt"
                      "scheme/state/tests/runtime-rt-qemu-test.rkt"
                      "scheme/state/tests/runtime-rt-stress-qemu-test.rkt"
                      "rt/tests/core/image-qemu-test.rkt")) '(qemu-runtime)]
       [(path-in? p '("scheme/runtime/objects.rt" "scheme/runtime/numbers.rt"
                      "scheme/runtime/hash.rt" "scheme/runtime/value-abi.rt"
                      "scheme/compiler/lower/"
                      "scheme/compiler/backend/"
                      "scheme/tests/qemu/support.rkt"
                      "scheme/tests/qemu/backend-qemu-test.rkt"
                      "scheme/tests/qemu/constant-qemu-test.rkt"
                      "scheme/tests/qemu/function-value-qemu-test.rkt"
                      "scheme/tests/qemu/module-init-test.rkt"
                      "scheme/tests/qemu/multi-module-test.rkt"
                      "scheme/tests/qemu/number-hash-qemu-test.rkt"
                      "scheme/tests/qemu/object-qemu-test.rkt"
                      "scheme/tests/qemu/record-qemu-test.rkt"
                      "scheme/tests/qemu/symbol-qemu-test.rkt"
                      "scheme/tests/qemu/tco-qemu-test.rkt"))
        '(qemu-basic)]
       [(path-in? p '("scheme/state/compiler/control-lower.rkt"
                      "scheme/state/compiler/snapshot-lower.rkt"
                      "scheme/state/compiler/lowering-state.rkt"))
        '(qemu-continuation)]
       [(path-in? p '("rt/runtime/" "rt/compiler/core/image-plan.rkt"
                      "rt/compiler/core/linker.rkt"
                      "rt/compiler/core/rt-abi.rkt"
                      "rt/compiler/core/world-init.rkt"
                      "scheme/state/runtime/" "scheme/state/compiler/layout.rkt"
                      "scheme/state/compiler/layout-table.rkt"
                      "scheme/state/compiler/layout-runtime.rkt"
                      "scheme/state/compiler/boundary-state.rkt"
                      "scheme/state/compiler/world-init.rkt"
                      "scheme/compiler/driver"))
        '(qemu-runtime)]
       [else '()]))))
