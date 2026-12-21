#lang racket/base

;; Deterministic sexp/summary views for Layer S3 scheme-state facets.
;;
;; Views are pure projections of typed facet values; they never consult or
;; mutate the store except through the value supplied by the view runner.

(provide register-scheme-state-views!)

(require racket/list
         (prefix-in ci: "../../core/info/api.rkt")
         "../../driver/session.rkt"
         "records.rkt")

;; ---------------------------------------------------------------------------
;; datum helpers

(define (label-chain l)
  (cond
    [(ci:label? l) (ci:label->chain l)]
    [(list? l) (append* (map label-chain l))]
    [else (list l)]))

(define (label-datum l)
  (cons 'label (label-chain l)))

(define (entry-field e key)
  (cond
    [(scheme-boundary-entry? e)
     (case key
       [(symbol) (scheme-boundary-entry-symbol e)]
       [(args) (scheme-boundary-entry-args e)]
       [(ret) (scheme-boundary-entry-ret e)]
       [(state-param) (scheme-boundary-entry-state-param e)]
       [(flags) (scheme-boundary-entry-flags e)]
       [else #f])]
    [(scheme-runtime-helper-entry? e)
     (case key
       [(symbol) (scheme-runtime-helper-entry-symbol e)]
       [(args) (scheme-runtime-helper-entry-args e)]
       [(ret) (scheme-runtime-helper-entry-ret e)]
       [(state-param) (scheme-runtime-helper-entry-state-param e)]
       [(flags) (scheme-runtime-helper-entry-flags e)]
       [else #f])]
    [else #f]))

(define (entry-datum e)
  (cond
    [(or (scheme-boundary-entry? e) (scheme-runtime-helper-entry? e))
     (list (if (scheme-runtime-helper-entry? e)
               'runtime-helper-entry
               'boundary-entry)
           (list 'symbol (label-datum (entry-field e 'symbol)))
           (list 'args (entry-field e 'args))
           (list 'ret (entry-field e 'ret))
           (list 'state-param (entry-field e 'state-param))
           (list 'flags (entry-field e 'flags)))]
    [else (ci:printable-value e)]))

(define (block-datum b)
  (list 'block
        (list 'name (scheme-layout-block-name b))
        (list 'size (scheme-layout-block-size b))
        (list 'offsets
              (for/list ([p (in-list (scheme-layout-block-offsets b))])
                (cons (car p) (cdr p))))))

(define (live-map-datum lm)
  (if (scheme-live-map-desc? lm)
      (list 'live-map
            (list 'frame-size (scheme-live-map-desc-frame-size lm))
            (list 'frame-layout
                  (label-datum (scheme-live-map-desc-frame-layout lm)))
            (list 'slots (scheme-live-map-desc-slots lm))
            (list 'mask-n (scheme-live-map-desc-mask-n lm))
            (list 'mask-words (scheme-live-map-desc-mask-words lm))
            (list 'live-slots (scheme-live-map-desc-live-slots lm))
            (list 'point (label-datum (scheme-live-map-desc-point lm)))
            (list 'kind (scheme-live-map-desc-kind lm)))
      (ci:printable-value lm)))

(define (live-map-summary lm)
  (if (scheme-live-map-desc? lm)
      (list 'live-map
            (list 'frame-size (scheme-live-map-desc-frame-size lm))
            (list 'slots (scheme-live-map-desc-slots lm))
            (list 'live-slots (length (scheme-live-map-desc-live-slots lm)))
            (list 'point
                  (label-datum (scheme-live-map-desc-point lm)))
            (list 'kind (scheme-live-map-desc-kind lm)))
      (ci:printable-value lm)))

(define (code-desc-datum cd)
  (if (scheme-code-desc? cd)
      (list 'code-desc
            (list 'entry (label-datum (scheme-code-desc-entry cd)))
            (list 'name (scheme-code-desc-name cd))
            (list 'frame-size (scheme-code-desc-frame-size cd))
            (list 'frame-layout-label
                  (label-datum (scheme-code-desc-frame-layout-label cd)))
            (list 'n-param (scheme-code-desc-n-param cd))
            (list 'n-env (scheme-code-desc-n-env cd))
            (list 'arity-flags (scheme-code-desc-arity-flags cd))
            (list 'required-arity (scheme-code-desc-required-arity cd))
            (list 'live-maps
                  (for/list ([entry (in-list (scheme-code-desc-live-maps cd))])
                    (list (label-datum (car entry))
                          (label-datum (cadr entry)))))
            (list 'flags (scheme-code-desc-flags cd)))
      (ci:printable-value cd)))

(define (code-desc-summary cd)
  (if (scheme-code-desc? cd)
      (list 'code-desc
            (list 'entry (label-datum (scheme-code-desc-entry cd)))
            (list 'name (scheme-code-desc-name cd))
            (list 'frame-size (scheme-code-desc-frame-size cd))
            (list 'n-param (scheme-code-desc-n-param cd))
            (list 'n-env (scheme-code-desc-n-env cd))
            (list 'arity-flags (scheme-code-desc-arity-flags cd))
            (list 'required-arity (scheme-code-desc-required-arity cd))
            (list 'live-maps (length (scheme-code-desc-live-maps cd))))
      (ci:printable-value cd)))

(define (case-desc-datum cd)
  (if (scheme-case-desc? cd)
      (list 'case-desc
            (list 'owner (label-datum (scheme-case-desc-owner cd)))
            (list 'label (label-datum (scheme-case-desc-desc-label cd)))
            (list 'entries
                  (for/list ([e (in-list (scheme-case-desc-entries cd))])
                    (list 'case-entry
                          (list 'min-arity (scheme-case-entry-min-arity e))
                          (list 'flags (scheme-case-entry-flags e))
                          (list 'desc-label
                                (label-datum
                                 (scheme-case-entry-desc-label e)))))))
      (ci:printable-value cd)))

(define (case-desc-summary cd)
  (if (scheme-case-desc? cd)
      (list 'case-desc
            (list 'owner (label-datum (scheme-case-desc-owner cd)))
            (list 'label (label-datum (scheme-case-desc-desc-label cd)))
            (list 'entries (scheme-case-desc-entry-count cd)))
      (ci:printable-value cd)))

(define (entries-from-value value)
  (cond
    [(scheme-boundary-manifest? value)
     (scheme-boundary-manifest-entries value)]
    [(list? value) value]
    [(or (scheme-boundary-entry? value)
         (scheme-runtime-helper-entry? value))
     (list value)]
    [else '()]))

(define (desc-list value)
  (cond
    [(list? value) value]
    [else (list value)]))

(define (register-pair! session facet entity-kind sexp-fn summary-fn)
  (session-register-view! session 'sexp facet entity-kind
                          (lambda (value _store) (sexp-fn value)))
  (session-register-view! session 'summary facet entity-kind
                          (lambda (value _store) (summary-fn value))))

(define (register-scheme-state-views! session)
  ;; (program, scheme/boundary-manifest)
  (register-pair!
   session 'scheme/boundary-manifest 'program
   (lambda (v)
     (if (scheme-boundary-manifest? v)
         (list 'scheme-boundary-manifest
               (list 'link-abi (scheme-boundary-manifest-link-abi v))
               (list 'entries
                     (map entry-datum (scheme-boundary-manifest-entries v))))
         (ci:printable-value v)))
   (lambda (v)
     (if (scheme-boundary-manifest? v)
         (list 'scheme-boundary-manifest
               (list 'link-abi (scheme-boundary-manifest-link-abi v))
               (list 'entries
                     (length (scheme-boundary-manifest-entries v))))
         (list 'scheme-boundary-manifest (list 'entries 0)))))

  ;; (program, scheme/runtime-helpers)
  (register-pair!
   session 'scheme/runtime-helpers 'program
   (lambda (v)
     (define es (entries-from-value v))
     (list 'scheme-runtime-helpers
           (list 'count (length es))
           (list 'entries (map entry-datum es))))
   (lambda (v)
     (define es (entries-from-value v))
     (list 'scheme-runtime-helpers (list 'count (length es)))))

  ;; (world, scheme/abi-layout)
  (register-pair!
   session 'scheme/abi-layout 'world
   (lambda (v)
     (if (scheme-abi-layout? v)
         (list 'scheme-abi-layout
               (list 'layout-constants
                     (scheme-abi-layout-layout-constants v))
               (list 'value-abi-constants
                     (scheme-abi-layout-value-abi-constants v))
               (list 'state-abi-constants
                     (scheme-abi-layout-state-abi-constants v))
               (list 'type-codes (scheme-abi-layout-type-codes v))
               (list 'blocks
                     (map block-datum (scheme-abi-layout-blocks v)))
               (list 'frozen-blocks
                     (map block-datum (scheme-abi-layout-frozen-blocks v)))
               (list 'rt-context-size (scheme-abi-layout-rt-context-size v))
               (list 'rt-init-desc-size
                     (scheme-abi-layout-rt-init-desc-size v))
               (list 'rt-stack-size (scheme-abi-layout-rt-stack-size v))
               (list 'rt-arena-size (scheme-abi-layout-rt-arena-size v)))
         (ci:printable-value v)))
   (lambda (v)
     (if (scheme-abi-layout? v)
         (list 'scheme-abi-layout
               (list 'layout-count
                     (length (scheme-abi-layout-layout-constants v)))
               (list 'value-abi-count
                     (length (scheme-abi-layout-value-abi-constants v)))
               (list 'state-abi-count
                     (length (scheme-abi-layout-state-abi-constants v)))
               (list 'type-code-count
                     (length (scheme-abi-layout-type-codes v)))
               (list 'blocks
                     (map scheme-layout-block-name
                          (scheme-abi-layout-blocks v)))
               (list 'frozen-blocks
                     (map (lambda (b)
                            (list (scheme-layout-block-name b)
                                  (scheme-layout-block-size b)))
                          (scheme-abi-layout-frozen-blocks v)))
               (list 'rt-context-size (scheme-abi-layout-rt-context-size v))
               (list 'rt-init-desc-size
                     (scheme-abi-layout-rt-init-desc-size v))
               (list 'rt-stack-size (scheme-abi-layout-rt-stack-size v))
               (list 'rt-arena-size (scheme-abi-layout-rt-arena-size v)))
         (ci:printable-value v))))

  ;; (module, scheme/global-roots)
  (register-pair!
   session 'scheme/global-roots 'module
   (lambda (v)
     (if (scheme-global-roots? v)
         (list 'scheme-global-roots
               (list 'count (length (scheme-global-roots-labels v)))
               (list 'labels
                     (map label-datum (scheme-global-roots-labels v))))
         (ci:printable-value v)))
   (lambda (v)
     (if (scheme-global-roots? v)
         (list 'scheme-global-roots
               (list 'count (length (scheme-global-roots-labels v))))
         (list 'scheme-global-roots (list 'count 0)))))

  ;; (function, scheme/live-map)
  (register-pair!
   session 'scheme/live-map 'function
   (lambda (v)
     (define ds (desc-list v))
     (list 'scheme-live-maps
           (list 'count (length ds))
           (list 'descs (map live-map-datum ds))))
   (lambda (v)
     (define ds (desc-list v))
     (list 'scheme-live-maps
           (list 'count (length ds))
           (list 'descs (map live-map-summary ds)))))

  ;; (function, scheme/code-desc)
  (register-pair!
   session 'scheme/code-desc 'function
   (lambda (v) (code-desc-datum v))
   (lambda (v) (code-desc-summary v)))

  ;; (function, scheme/case-desc)
  (register-pair!
   session 'scheme/case-desc 'function
   (lambda (v)
     (if (scheme-case-desc? v)
         (case-desc-datum v)
         (list 'scheme-case-desc
               (list 'count (length (desc-list v)))
               (list 'descs (map case-desc-datum (desc-list v))))))
   (lambda (v)
     (if (scheme-case-desc? v)
         (case-desc-summary v)
         (list 'scheme-case-desc
               (list 'count (length (desc-list v)))
               (list 'descs
                     (map case-desc-summary (desc-list v)))))))

  (void))
