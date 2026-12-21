#lang racket/base

;; Layer S3 public facade: scheme state / boundary / layout typed API.
;;
;; This layer owns the typed records/views and conversions between the new
;; store-facing contract and the frozen compat implementation.  It does not
;; require rebuild/scheme/frontend/** and does not modify compat.

(provide
 ;; typed records (re-exported for callers that require only the facade)
 (all-from-out "records.rkt")

 ;; facet registration
 register-scheme-state-facets!

 ;; runtime source manifest
 scheme-runtime-source-parts
 scheme-runtime-source-paths

 ;; boundary manifest / runtime helper conversion + validation
 scheme-boundary-manifest->typed
 scheme-typed-manifest->legacy
 scheme-combined-helper-manifest
 scheme-general-runtime-helper-typed-entries
 scheme-state-runtime-helper-typed-entries
 validate-scheme-boundary-manifest-typed
 scheme-boundary-manifest-diagnostics

 ;; layout / ABI
 scheme-layout-table-typed
 scheme-abi-layout-typed

 ;; world boot description / items / sections
 default-scheme-world-boot-desc
 scheme-boot-items
 scheme-boot-data-sections
 scheme-world-init-code-items
 scheme-world-init-desc-items
 scheme-world-boot-sections
 scheme-world-entry-world

 ;; metadata conversions
 scheme-meta->typed
 scheme-typed-meta->legacy
 typed->legacy-meta
 scheme-meta->legacy
 scheme-live-map->typed
 scheme-live-map-desc->legacy
 scheme-live-maps->typed
 scheme-live-map-descs->legacy
 scheme-code-desc->typed
 scheme-code-desc->legacy
 scheme-global-roots->typed
 scheme-app-args-table->legacy

 ;; pass-through lowering / metadata wrappers
 scheme-live-maps-for-function
 scheme-live-maps-for-function/profile
 scheme-code-desc-for-function
 scheme-code-desc-for-function/profile
 scheme-slot-liveness
 emit-boundary-call
 emit-boundary-call-sequence
 state-lower-control-prim!
 state-lower-continuation-dispatch!
 emit-state-get
 emit-resume-point
 emit-resume-jump
 emit-state-runtime-helper-call!
 state-runtime-helper-entries
 state-runtime-helper-find
 scheme-global-root-items
 scheme-control-globals
 scheme-symbol-intern-table-label
 scheme-symbol-intern-table-capacity
 scheme-symbol-intern-table-size
 scheme-module-init-label
 scheme-start-label
 lower-module-init-fun
 lower-scheme-start-fun

 ;; pass-through meta label/profile helpers
 make-core-scheme-meta
 core-scheme-meta?
 core-scheme-meta-n-param
 core-scheme-meta-n-env
 core-scheme-meta-flags
 core-scheme-arity-info
 core-fun-scheme-meta
 core-fun-scheme?
 scheme-frame-layout-label
 scheme-code-desc-label
 scheme-live-map-label
 scheme-case-desc-label
 scheme-empty-case-desc-label
 scheme-app-args-label
 scheme-point-label
 scheme-stack-fault-label
 scheme-trap-label
 scheme-snapshot-fault-label

 ;; GC boundary ABI pass-through
 gc-boundary-label
 gc-boundary-frame-size
 gc-boundary-param-offset
 gc-boundary-state-param)

(require racket/list
         racket/string
         (prefix-in ci: "../../core/info/api.rkt")
         (prefix-in ca: "../../core/artifact.rkt")
         (prefix-in cl: "../../compat/scheme/state/compiler/layout.rkt")
         (prefix-in cmeta: "../../compat/scheme/state/compiler/meta.rkt")
         (prefix-in cga: "../../compat/scheme/state/compiler/gc-abi.rkt")
         (prefix-in cgm: "../../compat/scheme/state/compiler/gc-meta.rkt")
         (prefix-in crh: "../../compat/scheme/state/compiler/runtime-helpers.rkt")
         (prefix-in cbh: "../../compat/scheme/state/compiler/boundary-state.rkt")
         (prefix-in csl: "../../compat/scheme/state/compiler/snapshot-lower.rkt")
         (prefix-in ccl: "../../compat/scheme/state/compiler/control-lower.rkt")
         (prefix-in cro: "../../compat/scheme/state/compiler/roots-lower.rkt")
         (prefix-in cwi: "../../compat/scheme/state/compiler/world-init.rkt")
         (prefix-in cman: "../../compat/scheme/compiler/boundary/manifest.rkt")
         (prefix-in chelp: "../../compat/scheme/compiler/boundary/helpers.rkt")
         (prefix-in crs: "../../compat/scheme/compiler/runtime-sources.rkt")
         (prefix-in rtabi: "../../compat/rt/compiler/core/rt-abi.rkt")
         (prefix-in olink: "../../compat/rt/compiler/core/link-contract.rkt")
         (prefix-in oldcore: "../../compat/rt/compiler/core/api.rkt")
         "../../driver/session.rkt"
         "records.rkt"
         "views.rkt")

;; ---------------------------------------------------------------------------
;; facet registration

(define (register-scheme-state-facets! session)
  (define store (session-store session))
  (for ([spec (in-list
               (list
                (list 'scheme/boundary-manifest 'program 'one
                      'scheme-boundary-manifest)
                (list 'scheme/runtime-helpers 'program 'one
                      '(listof scheme-runtime-helper-entry))
                (list 'scheme/abi-layout 'world 'one 'scheme-abi-layout)
                (list 'scheme/global-roots 'module 'one 'scheme-global-roots)
                (list 'scheme/live-map 'function 'one
                      '(listof scheme-live-map-desc))
                (list 'scheme/code-desc 'function 'one 'scheme-code-desc)
                (list 'scheme/case-desc 'function 'one 'scheme-case-desc)))])
    (define facet (car spec))
    (define owner (cadr spec))
    (define cardinality (caddr spec))
    (define value-kind (cadddr spec))
    (ci:register-schema!
     store
     (ci:make-facet-schema facet owner cardinality value-kind
                           #:producer 'scheme-state
                           #:dependencies '()
                           #:views '(sexp summary))))
  (register-scheme-state-views! session)
  (void))

;; ---------------------------------------------------------------------------
;; runtime source manifest (19 modules)
;;
;; `scheme-runtime-source-parts` keeps the canonical compat relative parts
;; (rt runtime / scheme runtime / scheme state runtime, in dependency order).
;; `scheme-runtime-source-paths` maps them to the new rebuild layout:
;;   - rt runtime .rt files stay under compat/rt/runtime (single frozen copy);
;;   - scheme runtime .rt files live under rebuild/scheme/runtime;
;;   - scheme state runtime .rt files live under rebuild/scheme/state/runtime.
;; Both scheme directories contain byte-identical copies of the compat .rt
;; files so every returned path exists under the rebuild root.

(define scheme-runtime-source-parts
  crs:runtime-module-relative-parts)

(define (normalize-rebuild-root root)
  ;; Accept either the `rebuild` directory itself or the repository root that
  ;; contains `rebuild/`.
  (define p (if (path? root) root (string->path root)))
  (if (and (directory-exists? (build-path p "rebuild"))
           (not (directory-exists? (build-path p "scheme"))))
      (build-path p "rebuild")
      p))

(define (runtime-part->path rebuild-root parts)
  (define root (normalize-rebuild-root rebuild-root))
  (cond
    [(and (= (length parts) 3)
          (equal? (car parts) "rt")
          (equal? (cadr parts) "runtime"))
     (apply build-path root "compat" "rt" "runtime" (cddr parts))]
    [(and (>= (length parts) 4)
          (equal? (take parts 3) '("scheme" "state" "runtime")))
     (apply build-path root "scheme" "state" "runtime" (drop parts 3))]
    [(and (>= (length parts) 3)
          (equal? (take parts 2) '("scheme" "runtime")))
     (apply build-path root "scheme" "runtime" (drop parts 2))]
    [else (apply build-path root parts)]))

(define (scheme-runtime-source-paths rebuild-root)
  (for/list ([parts (in-list scheme-runtime-source-parts)])
    (runtime-part->path rebuild-root parts)))

;; ---------------------------------------------------------------------------
;; L2 boundary manifest / runtime helper conversions

(define (legacy-boundary-entry->typed e make-entry)
  (unless (cman:boundary-entry? e)
    (raise-arguments-error 'scheme-boundary
                           "expected legacy boundary-entry"
                           "entry" e))
  (make-entry (cman:boundary-entry-symbol e)
              (cman:boundary-entry-args e)
              (cman:boundary-entry-ret e)
              (cman:boundary-entry-state-param e)
              (cman:boundary-entry-flags e)))

(define (->typed-boundary-entry e)
  (cond
    [(scheme-boundary-entry? e) e]
    [(scheme-runtime-helper-entry? e)
     (scheme-runtime-helper-entry->boundary-entry e)]
    [(cman:boundary-entry? e)
     (legacy-boundary-entry->typed e scheme-boundary-entry)]
    [else
     (raise-arguments-error 'scheme-boundary
                            "not a boundary entry"
                            "entry" e)]))

(define (->typed-runtime-helper-entry e)
  (cond
    [(scheme-runtime-helper-entry? e) e]
    [(scheme-boundary-entry? e)
     (scheme-boundary-entry->runtime-helper-entry e)]
    [(cman:boundary-entry? e)
     (legacy-boundary-entry->typed e scheme-runtime-helper-entry)]
    [else
     (raise-arguments-error 'scheme-boundary
                            "not a runtime helper entry"
                            "entry" e)]))

(define (scheme-boundary-manifest->typed x)
  (cond
    [(scheme-boundary-manifest? x) x]
    [(cman:scheme-boundary-manifest? x)
     (scheme-boundary-manifest
      (cman:scheme-boundary-manifest-link-abi x)
      (map ->typed-boundary-entry
           (cman:scheme-boundary-manifest-entries x)))]
    [(or (scheme-boundary-entry? x)
         (scheme-runtime-helper-entry? x)
         (cman:boundary-entry? x))
     (scheme-boundary-manifest
      cman:BOUNDARY-MANIFEST-VERSION
      (list (->typed-boundary-entry x)))]
    [(list? x)
     (scheme-boundary-manifest
      cman:BOUNDARY-MANIFEST-VERSION
      (map ->typed-boundary-entry x))]
    [else
     (raise-arguments-error 'scheme-boundary
                            "not a legacy boundary manifest or entry list"
                            "manifest" x)]))

(define (typed-entry->legacy e)
  (cond
    [(scheme-boundary-entry? e)
     (cman:make-boundary-entry
      (scheme-boundary-entry-symbol e)
      (scheme-boundary-entry-args e)
      (scheme-boundary-entry-ret e)
      (scheme-boundary-entry-state-param e)
      (scheme-boundary-entry-flags e))]
    [(scheme-runtime-helper-entry? e)
     (cman:make-boundary-entry
      (scheme-runtime-helper-entry-symbol e)
      (scheme-runtime-helper-entry-args e)
      (scheme-runtime-helper-entry-ret e)
      (scheme-runtime-helper-entry-state-param e)
      (scheme-runtime-helper-entry-flags e))]
    [(cman:boundary-entry? e) e]
    [else
     (raise-arguments-error 'scheme-boundary
                            "not a typed boundary entry"
                            "entry" e)]))

(define (scheme-typed-manifest->legacy x)
  (define entries
    (cond
      [(scheme-boundary-manifest? x)
       (scheme-boundary-manifest-entries x)]
      [(cman:scheme-boundary-manifest? x)
       (cman:scheme-boundary-manifest-entries x)]
      [(list? x) x]
      [(or (scheme-boundary-entry? x)
           (scheme-runtime-helper-entry? x)
           (cman:boundary-entry? x))
       (list x)]
      [else
       (raise-arguments-error 'scheme-boundary
                              "not a typed manifest or entry list"
                              "manifest" x)]))
  (cman:make-scheme-boundary-manifest
   (map typed-entry->legacy entries)))

(define (scheme-general-runtime-helper-typed-entries)
  (map ->typed-runtime-helper-entry
       (chelp:scheme-runtime-helper-entries)))

(define (scheme-state-runtime-helper-typed-entries)
  (map ->typed-runtime-helper-entry
       (crh:state-runtime-helper-entries)))

(define (scheme-combined-helper-manifest)
  (append (scheme-general-runtime-helper-typed-entries)
          (scheme-state-runtime-helper-typed-entries)))

;; ---------------------------------------------------------------------------
;; typed manifest validation -> core diagnostics (never raises)

(define (boundary-diagnostic code message [data '()])
  (ci:make-diagnostic 'scheme-boundary 'error 'scheme-boundary
                      #f #f code message data #f))

(define (raw-label-chain x)
  (cond
    [(ci:label? x) (ci:label->chain x)]
    [(list? x) (append* (map raw-label-chain x))]
    [else (list x)]))

(define (label-key x)
  (format "~s" (raw-label-chain x)))

(define (valid-label? x)
  (define chain (raw-label-chain x))
  (and (pair? chain)
       (andmap (lambda (p)
                 (or (symbol? p) (string? p) (exact-integer? p)))
               chain)))

(define (arg-conversion? x) (and (memq x '(raw addr fixnum boolean)) #t))
(define (ret-conversion? x) (and (memq x '(raw addr fixnum boolean void)) #t))

(define (record-field x key [default #f])
  (and (pair? x) (list? x)
       (let ([p (assq key (cdr x))])
         (if p (cadr p) default))))

(define (legacy-desc-field x key [default #f])
  (record-field x key default))

;; Local normalized ABI views (independent of new/compat record classes).
(struct abi-view (params ret-kind ret-width) #:transparent)
(struct export-view (kind abi) #:transparent)

(define (normalize-abi abi)
  (cond
    [(ca:code-abi? abi)
     (abi-view
      (for/list ([p (in-list (ca:code-abi-params abi))])
        (cons (ca:code-abi-param-kind p)
              (ca:code-abi-param-width p)))
      (ca:code-ret-kind (ca:code-abi-ret abi))
      (ca:code-ret-width (ca:code-abi-ret abi)))]
    [(olink:code-abi? abi)
     (abi-view
      (for/list ([p (in-list (olink:code-abi-params abi))])
        (cons (olink:code-abi-param-kind p)
              (olink:code-abi-param-width p)))
      (olink:code-ret-kind (olink:code-abi-ret abi))
      (olink:code-ret-width (olink:code-abi-ret abi)))]
    [else #f]))

(define (normalize-export-object e)
  (cond
    [(ca:code-export? e)
     (export-view 'code (normalize-abi (ca:code-export-abi e)))]
    [(ca:data-export? e) (export-view 'data #f)]
    [(ca:anchor-export? e) (export-view 'section-anchor #f)]
    [(ca:code-import? e)
     (export-view 'code (normalize-abi (ca:code-import-abi e)))]
    [(ca:data-import? e) (export-view 'data #f)]
    [(ca:anchor-import? e) (export-view 'section-anchor #f)]
    [(olink:export? e)
     (if (eq? (olink:export-kind e) 'code)
         (export-view 'code (normalize-abi (olink:export-abi e)))
         (export-view (olink:export-kind e) #f))]
    [(olink:import? e)
     (if (eq? (olink:import-kind e) 'code)
         (export-view 'code (normalize-abi (olink:import-abi e)))
         (export-view (olink:import-kind e) #f))]
    [else #f]))

(define (export-object-label e)
  (cond
    [(ca:code-export? e) (ca:code-export-symbol e)]
    [(ca:data-export? e) (ca:data-export-symbol e)]
    [(ca:anchor-export? e) (ca:anchor-export-symbol e)]
    [(ca:code-import? e) (ca:code-import-symbol e)]
    [(ca:data-import? e) (ca:data-import-symbol e)]
    [(ca:anchor-import? e) (ca:anchor-import-symbol e)]
    [(olink:export? e) (olink:export-symbol e)]
    [(olink:import? e) (olink:import-symbol e)]
    [else #f]))

(define (value->export-view v)
  (cond
    [(not v) (export-view 'none #f)]
    [else
     (or (normalize-export-object v)
         (let ([abi (normalize-abi v)])
           (and abi (export-view 'code abi)))
         (export-view 'unknown #f))]))

(define (exports->table exports)
  ;; key-string -> listof export-view (in input order; duplicates preserved so
  ;; validation can report ambiguous exports).
  (define table (make-hash))
  (define (add! label view)
    (when (and label view)
      (define k (label-key label))
      (hash-set! table k (append (hash-ref table k '()) (list view)))))
  (cond
    [(hash? exports)
     (for ([(k v) (in-hash exports)])
       (add! k (value->export-view v)))]
    [(vector? exports)
     (for ([entry (in-vector exports)])
       (define ev (normalize-export-object entry))
       (cond
         [ev (add! (export-object-label entry) ev)]
         [else (add! #f (value->export-view entry))]))]
    [(list? exports)
     (for ([entry (in-list exports)])
       (define ev (normalize-export-object entry))
       (cond
         [ev (add! (export-object-label entry) ev)]
         [(and (pair? entry) (not (list? entry)))
          (add! (car entry) (value->export-view (cdr entry)))]
         [(and (list? entry) (= (length entry) 2))
          (add! (car entry) (value->export-view (cadr entry)))]
         [else (void)]))]
    [else (void)])
  table)

(define (raw-entry->typed e)
  (with-handlers ([exn:fail? (lambda (_e) #f)])
    (cond
      [(scheme-boundary-entry? e) e]
      [(scheme-runtime-helper-entry? e)
       (scheme-runtime-helper-entry->boundary-entry e)]
      [(cman:boundary-entry? e)
       (legacy-boundary-entry->typed e scheme-boundary-entry)]
      [else #f])))

(define (param-raw8? p)
  (and (pair? p) (eq? (car p) 'raw) (= (cdr p) 8)))

(define (validate-entry e exports-table seen-duplicates)
  (define typed (raw-entry->typed e))
  (cond
    [(not typed)
     (list (boundary-diagnostic
            'malformed-entry
            (format "malformed boundary entry: ~s" e)
            (list (list 'entry e))))]
    [else
     (define symbol (scheme-boundary-entry-symbol typed))
     (define args (scheme-boundary-entry-args typed))
     (define ret (scheme-boundary-entry-ret typed))
     (define state-param (scheme-boundary-entry-state-param typed))
     (define flags (scheme-boundary-entry-flags typed))
     (define diags '())
     (define (add! code fmt . fmt-args)
       (set! diags
             (cons (boundary-diagnostic code (apply format fmt fmt-args)
                                        (list (list 'symbol symbol)
                                              (list 'entry e)))
                   diags)))
     (define symbol-ok? (valid-label? symbol))
     (unless symbol-ok?
       (add! 'invalid-symbol "boundary entry has invalid symbol label: ~s"
             symbol))
     (define args-ok?
       (and (list? args) (andmap arg-conversion? args)))
     (unless args-ok?
       (add! 'invalid-args
             "boundary entry ~a args must be conversions in (raw addr fixnum boolean): ~s"
             symbol args))
     (define ret-ok? (ret-conversion? ret))
     (unless ret-ok?
       (add! 'invalid-ret
             "boundary entry ~a has invalid result conversion: ~s"
             symbol ret))
     (define sp-ok?
       (or (eq? state-param #f)
           (exact-nonnegative-integer? state-param)))
     (unless sp-ok?
       (add! 'invalid-state-param
             "boundary entry ~a state-param must be #f or a nonnegative index: ~s"
             symbol state-param))
     (define flags-ok?
       (or (equal? flags '(leaf)) (equal? flags '(may-gc?))))
     (unless flags-ok?
       (add! 'invalid-flags
             "boundary entry ~a flags must be exactly (leaf) or (may-gc?): ~s"
             symbol flags))
     (when (and (equal? flags '(may-gc?))
                (not (exact-nonnegative-integer? state-param)))
       (add! 'may-gc-requires-state-param
             "boundary entry ~a may-gc? requires an integer state-param"
             symbol))
     ;; duplicate symbol detection
     (when symbol-ok?
       (define k (label-key symbol))
       (when (hash-has-key? seen-duplicates k)
         (add! 'duplicate-symbol
               "duplicate boundary-entry symbol: ~a" symbol))
       (hash-set! seen-duplicates k #t))
     (define structural-ok?
       (and symbol-ok? args-ok? ret-ok? sp-ok? flags-ok?
            (not (and (equal? flags '(may-gc?))
                      (not (exact-nonnegative-integer? state-param))))))
     (when structural-ok?
       (define k (label-key symbol))
       (define matches (hash-ref exports-table k '()))
       (cond
         [(null? matches)
          (add! 'missing-export
                "boundary entry ~a has no matching rt export" symbol)]
         [else
          (when (> (length matches) 1)
            (add! 'duplicate-export
                  "boundary entry ~a resolves to ~a rt code exports; expected unique"
                  symbol (length matches)))
          (define ev (car matches))
          (cond
            [(eq? (export-view-kind ev) 'none)
             (add! 'missing-export
                   "boundary entry ~a has no code ABI on its rt export" symbol)]
            [(not (eq? (export-view-kind ev) 'code))
             (add! 'export-not-code
                   "boundary entry ~a resolves to a ~a export, expected code"
                   symbol (export-view-kind ev))]
            [(not (export-view-abi ev))
             (add! 'missing-code-abi
                   "boundary entry ~a rt export has no code ABI" symbol)]
            [else
             (define abi (export-view-abi ev))
             (define params (abi-view-params abi))
             (define sp-index (and (exact-nonnegative-integer? state-param)
                                   state-param))
             (define expected-count
               (+ (length args) (if sp-index 1 0)))
             (unless (= expected-count (length params))
               (add! 'param-count-mismatch
                     "boundary entry ~a expects ~a rt params (~a args + ~a state slot), got ~a"
                     symbol expected-count (length args)
                     (if sp-index 1 0) (length params)))
             (when (and sp-index (>= sp-index (length params)))
               (add! 'state-param-out-of-range
                     "boundary entry ~a state-param index ~a is out of range for ~a rt params"
                     symbol sp-index (length params)))
             (for ([p (in-list params)] [i (in-naturals)])
               (unless (param-raw8? p)
                 (add! 'param-not-raw8
                       "boundary entry ~a rt param ~a must be raw width 8, got ~s"
                       symbol i p)))
             (define ret-ok-abi?
               (cond
                 [(eq? ret 'void)
                  (eq? (abi-view-ret-kind abi) 'void)]
                 [else
                  (and (eq? (abi-view-ret-kind abi) 'raw)
                       (= (or (abi-view-ret-width abi) -1) 8))]))
             (unless ret-ok-abi?
               (add! 'ret-incompatible
                     "boundary entry ~a ret conversion ~a is incompatible with rt ret ~s/~s"
                     symbol ret
                     (abi-view-ret-kind abi)
                     (abi-view-ret-width abi)))])]))
     (reverse diags)]))

(define (extract-validation-entries input)
  ;; -> (values entries link-abi-diags)
  (cond
    [(scheme-boundary-manifest? input)
     (define ds
       (if (= (scheme-boundary-manifest-link-abi input)
              cman:BOUNDARY-MANIFEST-VERSION)
           '()
           (list (boundary-diagnostic
                  'invalid-link-abi
                  (format "unsupported boundary manifest link-abi: ~s"
                          (scheme-boundary-manifest-link-abi input))))))
     (values (scheme-boundary-manifest-entries input) ds)]
    [(cman:scheme-boundary-manifest? input)
     (define ds
       (if (= (cman:scheme-boundary-manifest-link-abi input)
              cman:BOUNDARY-MANIFEST-VERSION)
           '()
           (list (boundary-diagnostic
                  'invalid-link-abi
                  (format "unsupported boundary manifest link-abi: ~s"
                          (cman:scheme-boundary-manifest-link-abi input))))))
     (values (cman:scheme-boundary-manifest-entries input) ds)]
    [(or (scheme-boundary-entry? input)
         (scheme-runtime-helper-entry? input)
         (cman:boundary-entry? input))
     (values (list input) '())]
    [(list? input) (values input '())]
    [else
     (values '()
             (list (boundary-diagnostic
                    'malformed-manifest
                    (format "expected a boundary manifest or entry list, got ~s"
                            input))))]))

(define (validate-scheme-boundary-manifest-typed input exports)
  (with-handlers
      ([exn:fail?
        (lambda (e)
          (list (boundary-diagnostic
                 'validation-error
                 (format "boundary manifest validation failed: ~a"
                         (exn-message e)))) )])
    (define-values (entries prefix-diags)
      (extract-validation-entries input))
    (define exports-ok? (or (hash? exports) (list? exports) (vector? exports)))
    (define table (if exports-ok? (exports->table exports) (make-hash)))
    (define prefix
      (append
       prefix-diags
       (if exports-ok?
           '()
           (list (boundary-diagnostic
                  'invalid-exports
                  (format "rt export table must be a hash or export list, got ~s"
                          exports))))))
    (define seen (make-hash))
    (append prefix
            (append*
             (for/list ([e (in-list entries)])
               (validate-entry e table seen))))))

(define (scheme-boundary-manifest-diagnostics manifest exports)
  (with-handlers
      ([exn:fail?
        (lambda (e)
          (list (boundary-diagnostic
                 'malformed-manifest
                 (format "malformed boundary manifest: ~a" (exn-message e)))) )])
    (validate-scheme-boundary-manifest-typed
     (scheme-boundary-manifest->typed manifest)
     exports)))

;; ---------------------------------------------------------------------------
;; layout / ABI typed representation derived from compat single source

(define (sorted-constants constants)
  (sort (for/list ([p (in-list constants)])
          (cons (car p) (cdr p)))
        string<?
        #:key (lambda (p) (symbol->string (car p)))))

(define (sorted-offsets offsets)
  (sort (for/list ([p (in-list offsets)])
          (cons (car p) (cdr p)))
        string<?
        #:key (lambda (p) (symbol->string (car p)))))

(define (make-block name size offsets)
  (scheme-layout-block name size (sorted-offsets offsets)))

(define (compute-layout-table)
  (define all (sorted-constants cl:state-layout-constants))
  (define value (sorted-constants cl:value-abi-constants))
  (define state (sorted-constants cl:state-abi-constants))
  (define blocks
    (list
     (make-block 'boundary-state cl:boundary-state-size
                 cl:boundary-state-offsets)
     (make-block 'world-context cl:world-context-size
                 cl:world-context-offsets)
     (make-block 'init-desc cl:init-desc-size
                 cl:init-desc-offsets)
     (make-block 'runtime-state cl:runtime-state-size
                 cl:runtime-state-offsets)))
  (scheme-layout-table all value state blocks))

(define (compute-abi-layout)
  (define table (compute-layout-table))
  (define value (scheme-layout-table-value-abi-constants table))
  (define state (scheme-layout-table-state-abi-constants table))
  (define all (scheme-layout-table-layout-constants table))
  (define type-codes
    (filter (lambda (p)
              (regexp-match? #rx"^type-" (symbol->string (car p))))
            all))
  (define frozen-blocks
    (list
     (make-block 'rt-context rtabi:rt-context-size
                 rtabi:rt-context-offsets)
     (make-block 'rt-init-desc rtabi:rt-init-desc-size
                 rtabi:rt-init-desc-offsets)))
  (scheme-abi-layout
   table value state all type-codes
   (scheme-layout-table-blocks table)
   frozen-blocks
   rtabi:rt-context-size
   rtabi:rt-init-desc-size
   rtabi:rt-stack-size
   rtabi:rt-arena-size))

(define cached-layout-table (compute-layout-table))
(define cached-abi-layout (compute-abi-layout))

(define (scheme-layout-table-typed)
  cached-layout-table)

(define (scheme-abi-layout-typed)
  cached-abi-layout)

;; ---------------------------------------------------------------------------
;; world boot / init-description wrappers + typed boot desc

(define scheme-boot-items cwi:scheme-boot-items)
(define scheme-boot-data-sections cwi:scheme-boot-data-sections)
(define scheme-world-init-code-items cwi:scheme-world-init-code-items)
(define scheme-world-init-desc-items cwi:scheme-world-init-desc-items)
(define scheme-world-entry-world cwi:scheme-world-entry-world)

(define (section-reserve-size sections section-name)
  (define s
    (findf (lambda (sec) (eq? (oldcore:section-name sec) section-name))
           sections))
  (and s
       (let ([it
              (findf (lambda (item)
                       (and (pair? item)
                            (list? item)
                            (eq? (car item) 'reserve)))
                     (oldcore:section-items s))])
         (and it (cadr it)))))

(define (default-scheme-world-boot-desc
         #:entry-world [entry-world cwi:scheme-world-entry-world]
         #:entry-label [entry-label '__scheme-start]
         #:boot-label [boot-label 'scheme-boot]
         #:halt-label [halt-label 'scheme-halt]
         #:underflow-label [underflow-label 'underflow_entry]
         #:expected [expected #f])
  (define sections (cwi:scheme-boot-data-sections))
  (define (need-size name)
    (or (section-reserve-size sections name)
        (raise-arguments-error 'scheme-world-boot
                               "missing boot data section reserve size"
                               "section" name)))
  (scheme-world-boot-desc
   entry-world
   entry-label
   boot-label
   halt-label
   underflow-label
   expected
   (need-size 'scheme-stack-arena)
   (need-size 'scheme-snapshot-arena)
   (need-size 'scheme-heap-a)
   rtabi:rt-stack-size
   rtabi:rt-arena-size
   rtabi:rt-context-size
   rtabi:rt-init-desc-size))

(define (scheme-world-boot-sections
         [rt-frame-map #f]
         #:rt-frame-map [rt-frame-map-kw #f]
         #:entry-label [entry-label '__scheme-start]
         #:halt-label [halt-label 'scheme-halt]
         #:boot-label [boot-label 'scheme-boot]
         #:expected [expected #f]
         #:underflow-label [underflow-label 'underflow_entry]
         #:include-data? [include-data? #t])
  (define fm (or rt-frame-map-kw rt-frame-map))
  (define code-items
    (append
     (cwi:scheme-boot-items entry-label halt-label
                            #:expected expected #:boot-label boot-label)
     (if fm
         (cwi:scheme-world-init-code-items fm)
         '())))
  (define base
    (list
     (oldcore:make-section 'boot 'code 4 code-items)
     (oldcore:make-section
      'boundary-rodata 'data 8
      (cwi:scheme-world-init-desc-items
       #:entry-label entry-label
       #:halt-label halt-label
       #:underflow-label underflow-label))))
  (if include-data?
      (append base (cwi:scheme-boot-data-sections))
      base))

;; ---------------------------------------------------------------------------
;; metadata conversions

(define (scheme-meta->typed m)
  (cond
    [(not m) #f]
    [(scheme-function-meta? m) m]
    [(cmeta:core-scheme-meta? m)
     (scheme-function-meta (cmeta:core-scheme-meta-n-param m)
                           (cmeta:core-scheme-meta-n-env m)
                           (cmeta:core-scheme-meta-flags m))]
    [else
     (raise-arguments-error 'scheme-meta
                            "not a scheme function metadata value"
                            "meta" m)]))

(define (scheme-typed-meta->legacy m)
  (cond
    [(not m) #f]
    [(cmeta:core-scheme-meta? m) m]
    [(scheme-function-meta? m)
     (cmeta:make-core-scheme-meta (scheme-function-meta-n-param m)
                                  (scheme-function-meta-n-env m)
                                  (scheme-function-meta-flags m))]
    [else
     (raise-arguments-error 'scheme-meta
                            "not a typed scheme function metadata value"
                            "meta" m)]))

(define typed->legacy-meta scheme-typed-meta->legacy)
(define scheme-meta->legacy scheme-typed-meta->legacy)

(define (scheme-live-map->typed lm)
  (cond
    [(scheme-live-map-desc? lm) lm]
    [(and (list? lm) (pair? lm) (eq? (car lm) 'live-map))
     (define mask (legacy-desc-field lm 'live-mask))
     (define slots (legacy-desc-field lm 'slots))
     (define mask-n
       (if (and (list? mask) (pair? mask) (eq? (car mask) 'bits))
           (cadr mask)
           slots))
     (define mask-words
       (if (and (list? mask) (pair? mask) (eq? (car mask) 'bits)
                (pair? (cddr mask)))
           (caddr mask)
           '()))
     (scheme-live-map-desc
      (legacy-desc-field lm 'frame-size)
      (legacy-desc-field lm 'frame-layout)
      slots
      mask-n
      mask-words
      (let ([ls (legacy-desc-field lm 'live-slots)])
        (if ls ls '()))
      (legacy-desc-field lm 'point)
      (legacy-desc-field lm 'kind))]
    [else
     (raise-arguments-error 'scheme-live-map
                            "not a live-map descriptor"
                            "live-map" lm)]))

(define (scheme-live-map-desc->legacy lm)
  (unless (scheme-live-map-desc? lm)
    (raise-arguments-error 'scheme-live-map
                           "not a typed scheme-live-map-desc"
                           "live-map" lm))
  (list 'live-map
        (list 'frame-size (scheme-live-map-desc-frame-size lm))
        (list 'frame-layout (scheme-live-map-desc-frame-layout lm))
        (list 'slots (scheme-live-map-desc-slots lm))
        (list 'live-mask
              (list 'bits
                    (scheme-live-map-desc-mask-n lm)
                    (scheme-live-map-desc-mask-words lm)))
        (list 'live-slots (scheme-live-map-desc-live-slots lm))
        (list 'point (scheme-live-map-desc-point lm))
        (list 'kind (scheme-live-map-desc-kind lm))))

(define (scheme-live-maps->typed lms)
  (map (lambda (entry)
         (cond
           [(scheme-live-map-desc? entry) entry]
           [(and (list? entry)
                 (pair? entry)
                 (pair? (cdr entry))
                 (list? (cadr entry))
                 (pair? (cadr entry))
                 (eq? (car (cadr entry)) 'live-map))
            (scheme-live-map->typed (cadr entry))]
           [(and (list? entry) (pair? entry)
                 (eq? (car entry) 'live-map))
            (scheme-live-map->typed entry)]
           [else
            (raise-arguments-error 'scheme-live-map
                                   "not a live-map or (point live-map) pair"
                                   "entry" entry)]))
       lms))

(define (scheme-live-map-descs->legacy descs)
  (map (lambda (d)
         (if (scheme-live-map-desc? d)
             (scheme-live-map-desc->legacy d)
             d))
       descs))

(define (scheme-code-desc->typed cd)
  (cond
    [(scheme-code-desc? cd) cd]
    [(and (list? cd) (pair? cd) (eq? (car cd) 'code-desc))
     (scheme-code-desc
      (legacy-desc-field cd 'entry)
      (legacy-desc-field cd 'name)
      (legacy-desc-field cd 'frame-size)
      (legacy-desc-field cd 'frame-layout-label)
      (legacy-desc-field cd 'n-param)
      (legacy-desc-field cd 'n-env)
      (legacy-desc-field cd 'arity-flags)
      (legacy-desc-field cd 'required-arity)
      (let ([lms (legacy-desc-field cd 'live-maps)])
        (or lms '()))
      (let ([flags (legacy-desc-field cd 'flags)])
        (or flags '())))]
    [else
     (raise-arguments-error 'scheme-code-desc
                            "not a code-desc descriptor"
                            "code-desc" cd)]))

(define (scheme-code-desc->legacy cd)
  (unless (scheme-code-desc? cd)
    (raise-arguments-error 'scheme-code-desc
                           "not a typed scheme-code-desc"
                           "code-desc" cd))
  (list 'code-desc
        (list 'entry (scheme-code-desc-entry cd))
        (list 'name (scheme-code-desc-name cd))
        (list 'frame-size (scheme-code-desc-frame-size cd))
        (list 'frame-layout-label
              (scheme-code-desc-frame-layout-label cd))
        (list 'n-param (scheme-code-desc-n-param cd))
        (list 'n-env (scheme-code-desc-n-env cd))
        (list 'arity-flags (scheme-code-desc-arity-flags cd))
        (list 'required-arity (scheme-code-desc-required-arity cd))
        (list 'live-maps (scheme-code-desc-live-maps cd))
        (list 'flags (scheme-code-desc-flags cd))))

(define (scheme-global-roots->typed x)
  (cond
    [(scheme-global-roots? x) x]
    [(and (list? x) (pair? x) (oldcore:core-module? x))
     (scheme-global-roots
      (for/list ([g (in-list (oldcore:core-module-globals x))]
                 #:when (eq? (oldcore:core-global-type g) oldcore:val-type))
        (oldcore:core-global-label g)))]
    [(list? x) (scheme-global-roots x)]
    [else
     (raise-arguments-error 'scheme-global-roots
                            "expected module or list of root labels"
                            "value" x)]))

(define (scheme-app-args-table->legacy t)
  (unless (scheme-app-args-table? t)
    (raise-arguments-error 'scheme-app-args
                           "not a typed scheme-app-args-table"
                           "table" t))
  (list 'app-args
        (list 'label (scheme-app-args-table-label t))
        (list 'offsets (scheme-app-args-table-offsets t))))

;; ---------------------------------------------------------------------------
;; minimal liveness/role profile used when a caller does not supply one

(define (make-state-op name
                       #:schema [schema #f]
                       #:roles [roles #f]
                       #:arity [arity #f]
                       #:barrier [barrier #f])
  (oldcore:make-op-spec name
                        #:schema schema
                        #:roles roles
                        #:arity arity
                        #:barrier barrier))

(define (last-label-roles pos nargs)
  (if (= pos (sub1 nargs)) 'label 'mem-value))

(define (call-like-roles pos nargs)
  (cond
    [(= pos 0) 'dst-mem]
    [(= pos 1) 'code]
    [(= pos (sub1 nargs)) 'label]
    [else 'mem-value]))

(define (boundary-call-roles pos nargs)
  (cond
    [(= pos 0) 'dst-mem]
    [(= pos 1) 'code]
    [(= pos 2) 'sig]
    [(= pos 3) 'flags]
    [(= pos 4) 'imm]
    [(= pos 5) 'state]
    [(= pos (sub1 nargs)) 'label]
    [else 'mem-value]))

(define scheme-state-liveness-ops
  (list
   (make-state-op 'const #:schema '((0 dst-mem) (1 const)))
   (make-state-op 'mov #:schema '((0 dst-mem) (1 value)))
   (make-state-op 'binop #:schema '((0 op) (1 dst) (2 value) (3 value)))
   (make-state-op 'cmp #:schema '((0 cc) (1 dst) (2 value) (3 value)))
   (make-state-op 'norm #:schema '((0 dst) (1 value) (2 type)))
   (make-state-op 'lea #:schema '((0 dst) (1 addr) (2 value)))
   (make-state-op 'load #:schema '((0 type) (1 dst) (2 addr) (3 imm)))
   (make-state-op 'store #:schema '((0 type) (1 addr) (2 imm) (3 mem-value)))
   (make-state-op 'copy-bytes #:schema '((0 addr) (1 addr) (2 imm)))
   (make-state-op 'zero-bytes #:schema '((0 addr) (1 imm)))
   (make-state-op 'global-get #:schema '((0 dst) (1 global)))
   (make-state-op 'global-set #:schema '((0 global) (1 mem-value)))
   (make-state-op 'brz #:schema '((0 value) (1 label) (2 label)))
   (make-state-op 'brnz #:schema '((0 value) (1 label) (2 label)))
   (make-state-op 'jump #:schema '((0 label)))
   (make-state-op 'ret #:schema '((0 mem-value)))
   (make-state-op 'call #:roles call-like-roles)
   (make-state-op 'tailcall #:roles (lambda (pos nargs)
                                      (if (= pos 0) 'code 'mem-value)))
   (make-state-op 'trap #:schema '())
   (make-state-op 'safepoint #:schema '((0 label)))
   (make-state-op 'alloc #:schema '((0 dst-mem) (1 imm) (2 imm) (3 imm)
                                    (4 state)))
   (make-state-op 'state-get #:schema '((0 op) (1 dst)))
   (make-state-op 'app
                  #:roles (lambda (pos nargs)
                            (cond
                              [(= pos 0) 'dst-mem]
                              [(= pos (sub1 nargs)) 'label]
                              [else 'mem-value])))
   (make-state-op 'app-list
                  #:roles (lambda (pos nargs)
                            (cond
                              [(= pos 0) 'dst-mem]
                              [(= pos (sub1 nargs)) 'label]
                              [else 'mem-value])))
   (make-state-op 'tailcall-app #:roles last-label-roles)
   (make-state-op 'tailcall-app-list #:roles last-label-roles)
   (make-state-op 'boundary-call #:roles boundary-call-roles)
   (make-state-op 'resume-point #:schema '((0 mem-value)))
   (make-state-op 'resume-jump #:schema '((0 mem-value)))))

(define scheme-state-liveness-profile
  (oldcore:backend-profile
   'scheme-state-liveness
   1
   oldcore:standard-roles
   scheme-state-liveness-ops
   (oldcore:abi-profile 'scheme-state 16
                        #f
                        (lambda (_) #t)
                        (lambda (_) '())
                        '() '())
   (oldcore:pipeline-profile '() '() '() #f #f)
   (oldcore:metadata-profile #f)
   (oldcore:artifact-profile #f)))

(define (profile-or-default profile)
  (or profile scheme-state-liveness-profile))

(define (scheme-live-maps-for-function fun layout [profile #f])
  (cgm:scheme-live-maps-for-fun/profile (profile-or-default profile)
                                        fun layout))

(define (scheme-live-maps-for-function/profile profile fun layout)
  (scheme-live-maps-for-function fun layout profile))

(define (scheme-code-desc-for-function fun layout live-maps)
  (cgm:scheme-code-desc-for-fun/profile fun layout live-maps))

(define (scheme-code-desc-for-function/profile fun layout live-maps)
  (scheme-code-desc-for-function fun layout live-maps))

(define (scheme-slot-liveness fun cfg [profile #f])
  (cgm:scheme-slot-liveness/profile (profile-or-default profile) fun cfg))

;; ---------------------------------------------------------------------------
;; pass-through compat lowering/state wrappers

(define emit-boundary-call cbh:emit-boundary-call)
(define emit-boundary-call-sequence cbh:emit-boundary-call-sequence)
(define state-lower-control-prim! ccl:state-lower-control-prim!)
(define state-lower-continuation-dispatch!
  ccl:state-lower-continuation-dispatch!)
(define emit-state-get csl:emit-state-get)
(define emit-resume-point csl:emit-resume-point)
(define emit-resume-jump csl:emit-resume-jump)
(define emit-state-runtime-helper-call!
  crh:emit-state-runtime-helper-call!)
(define state-runtime-helper-entries crh:state-runtime-helper-entries)
(define state-runtime-helper-find crh:state-runtime-helper-find)

(define scheme-global-root-items cro:scheme-global-root-items)
(define scheme-control-globals cro:scheme-control-globals)
(define scheme-symbol-intern-table-label
  cro:scheme-symbol-intern-table-label)
(define scheme-symbol-intern-table-capacity
  cro:scheme-symbol-intern-table-capacity)
(define scheme-symbol-intern-table-size
  cro:scheme-symbol-intern-table-size)
(define scheme-module-init-label cro:scheme-module-init-label)
(define scheme-start-label cro:scheme-start-label)
(define lower-module-init-fun cro:lower-module-init-fun)
(define lower-scheme-start-fun cro:lower-scheme-start-fun)

(define make-core-scheme-meta cmeta:make-core-scheme-meta)
(define core-scheme-meta? cmeta:core-scheme-meta?)
(define core-scheme-meta-n-param cmeta:core-scheme-meta-n-param)
(define core-scheme-meta-n-env cmeta:core-scheme-meta-n-env)
(define core-scheme-meta-flags cmeta:core-scheme-meta-flags)
(define core-scheme-arity-info cmeta:core-scheme-arity-info)
(define core-fun-scheme-meta cmeta:core-fun-scheme-meta)
(define core-fun-scheme? cmeta:core-fun-scheme?)
(define scheme-frame-layout-label cmeta:scheme-frame-layout-label)
(define scheme-code-desc-label cmeta:scheme-code-desc-label)
(define scheme-live-map-label cmeta:scheme-live-map-label)
(define scheme-case-desc-label cmeta:scheme-case-desc-label)
(define scheme-empty-case-desc-label cmeta:scheme-empty-case-desc-label)
(define scheme-app-args-label cmeta:scheme-app-args-label)
(define scheme-point-label cmeta:scheme-point-label)
(define scheme-stack-fault-label cmeta:scheme-stack-fault-label)
(define scheme-trap-label cmeta:scheme-trap-label)
(define scheme-snapshot-fault-label cmeta:scheme-snapshot-fault-label)

(define gc-boundary-label cga:gc-boundary-label)
(define gc-boundary-frame-size cga:gc-boundary-frame-size)
(define gc-boundary-param-offset cga:gc-boundary-param-offset)
(define gc-boundary-state-param cga:gc-boundary-state-param)
