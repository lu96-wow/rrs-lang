#lang racket/base

;; L2 scheme boundary manifest: printable s-exp contract for scheme -> rt calls.
;;
;; L2 consumes L1 raw code exports (world.rkt / link-contract.rkt) and adds
;; consumer-side conversion types plus GC/control flags.  None of these fields
;; enter L1 exports/imports or the raw code ABI.
;;
;; Canonical manifest shape:
;;
;;   (scheme-boundary-manifest
;;     (link-abi 1)
;;     (entries
;;       ((boundary-entry
;;          (symbol (<link-label>))
;;          (args (<arg-conversion> ...))
;;          (ret <ret-conversion>)
;;          (state-param #f | <rt-param-index>)
;;          (flags (leaf) | (may-gc?)))
;;        ...)))
;;
;; `args` describes only the scheme-visible arguments, in order.  When
;; `state-param` is an index, the compiler inserts the raw 8-byte per-process
;; context/state handle at that RT parameter position; otherwise the RT
;; parameter list corresponds one-to-one with `args`.
;;
;; Flags are lowering metadata: `leaf` skips publishing the boundary-state
;; live-map; `may-gc?` publishes the return-point live-map and therefore
;; requires a `state-param` slot.  Flags never appear in L1 ABI matching.

(provide BOUNDARY-MANIFEST-VERSION
         boundary-manifest-version
         boundary-arg-conversion? boundary-ret-conversion?
         boundary-entry? make-boundary-entry
         boundary-entry-symbol boundary-entry-args boundary-entry-ret
         boundary-entry-state-param boundary-entry-flags
         scheme-boundary-manifest? make-scheme-boundary-manifest
         scheme-boundary-manifest-link-abi scheme-boundary-manifest-entries
         validate-boundary-entry validate-scheme-boundary-manifest
         boundary-entry-find
         boundary-manifest-diagnostics
         scheme-boundary-manifest->string string->scheme-boundary-manifest)

(require racket/list
         racket/port
         "../../../rt/compiler/common/sexp.rkt"
         "../../../rt/compiler/common/diagnostic.rkt"
         "../../../rt/compiler/core/link-contract.rkt")

(define BOUNDARY-MANIFEST-VERSION 1)

;; Scheme-facing value conversions for raw 8-byte words.
;; `void` is valid only for results.
(define arg-conversions '(raw addr fixnum boolean))
(define ret-conversions '(raw addr fixnum boolean void))

(define (boundary-manifest-version) BOUNDARY-MANIFEST-VERSION)
(define (boundary-arg-conversion? x) (and (memq x arg-conversions) #t))
(define (boundary-ret-conversion? x) (and (memq x ret-conversions) #t))

;; ---------------------------------------------------------------------------
;; shapes and accessors

(define (boundary-entry? x)
  (and (tagged-list? x 'boundary-entry)
       (keyed-record? x 'boundary-entry)))
(define (make-boundary-entry symbol args ret state-param
                             [flags '(may-gc?)])
  (list 'boundary-entry
        (list 'symbol symbol)
        (list 'args args)
        (list 'ret ret)
        (list 'state-param state-param)
        (list 'flags flags)))
(define (boundary-entry-symbol e) (tagged-field e 'symbol))
(define (boundary-entry-args e) (tagged-field e 'args))
(define (boundary-entry-ret e) (tagged-field e 'ret))
(define (boundary-entry-state-param e) (tagged-field e 'state-param))
(define (boundary-entry-flags e) (tagged-field e 'flags))

(define (scheme-boundary-manifest? x)
  (and (tagged-list? x 'scheme-boundary-manifest)
       (keyed-record? x 'scheme-boundary-manifest)))
(define (make-scheme-boundary-manifest entries)
  (list 'scheme-boundary-manifest
        (list 'link-abi BOUNDARY-MANIFEST-VERSION)
        (list 'entries entries)))
(define (scheme-boundary-manifest-link-abi m)
  (tagged-field m 'link-abi))
(define (scheme-boundary-manifest-entries m)
  (tagged-field m 'entries))

(define (chain-key label) (format "~s" (link-label->chain label)))

(define (boundary-entry-find entries symbol)
  (define key (chain-key symbol))
  (findf (lambda (e)
           (and (boundary-entry? e)
                (equal? (chain-key (boundary-entry-symbol e)) key)))
         entries))

;; ---------------------------------------------------------------------------
;; structural validation

(define (validate-boundary-entry e)
  (unless (boundary-entry? e)
    (raise-arguments-error 'boundary-manifest "not a boundary-entry" "entry" e))
  (unless (equal? (field-keys e) '(symbol args ret state-param flags))
    (raise-arguments-error 'boundary-manifest
                           "boundary-entry fields must be symbol/args/ret/state-param/flags in order"
                           "entry" e))
  (define symbol (boundary-entry-symbol e))
  (unless (link-label? symbol)
    (raise-arguments-error 'boundary-manifest "bad symbol label" "entry" e))
  (define args (boundary-entry-args e))
  (unless (list? args)
    (raise-arguments-error 'boundary-manifest "args must be a list" "entry" e))
  (for ([a (in-list args)])
    (unless (boundary-arg-conversion? a)
      (raise-arguments-error 'boundary-manifest "bad argument conversion"
                             "entry" e "conversion" a)))
  (define ret (boundary-entry-ret e))
  (unless (boundary-ret-conversion? ret)
    (raise-arguments-error 'boundary-manifest "bad result conversion"
                           "entry" e "conversion" ret))
  (define state-param (boundary-entry-state-param e))
  (unless (or (eq? state-param #f)
              (exact-nonnegative-integer? state-param))
    (raise-arguments-error 'boundary-manifest
                           "state-param must be #f or a nonnegative index"
                           "entry" e))
  (define flags (boundary-entry-flags e))
  (unless (or (equal? flags '(leaf)) (equal? flags '(may-gc?)))
    (raise-arguments-error 'boundary-manifest
                           "flags must be exactly (leaf) or (may-gc?)"
                           "entry" e))
  (when (and (equal? flags '(may-gc?)) (eq? state-param #f))
    (raise-arguments-error 'boundary-manifest
                           "may-gc? entry requires a state-param index"
                           "entry" e))
  e)

(define (validate-scheme-boundary-manifest m)
  (unless (scheme-boundary-manifest? m)
    (raise-arguments-error 'boundary-manifest
                           "not a scheme-boundary-manifest" "manifest" m))
  (unless (equal? (field-keys m) '(link-abi entries))
    (raise-arguments-error 'boundary-manifest
                           "manifest fields must be link-abi/entries in order"
                           "manifest" m))
  (unless (= (scheme-boundary-manifest-link-abi m) BOUNDARY-MANIFEST-VERSION)
    (raise-arguments-error 'boundary-manifest
                           "unsupported boundary manifest link-abi"
                           "link-abi" (scheme-boundary-manifest-link-abi m)))
  (define entries (scheme-boundary-manifest-entries m))
  (unless (list? entries)
    (raise-arguments-error 'boundary-manifest
                           "entries must be a list" "manifest" m))
  (for ([e (in-list entries)]) (validate-boundary-entry e))
  (define keys
    (map (lambda (e) (chain-key (boundary-entry-symbol e))) entries))
  (unless (= (length keys) (length (remove-duplicates keys)))
    (raise-arguments-error 'boundary-manifest
                           "duplicate boundary-entry symbols"
                           "symbols" keys))
  m)

;; ---------------------------------------------------------------------------
;; ABI compatibility against L1 code exports

;; Return printable diagnostics (never raises for ABI mismatch; malformed
;; manifests/exports are still rejected by their contract validators).
(define (diag entry msg)
  (make-diagnostic* 'scheme-boundary msg entry #f 'boundary #f))

(define (param-raw8? p)
  (and (code-abi-param? p)
       (eq? (code-abi-param-kind p) 'raw)
       (= (code-abi-param-width p) 8)))

(define (ret-compatible? conversion r)
  (case conversion
    [(void) (eq? (code-ret-kind r) 'void)]
    [else
     (and (eq? (code-ret-kind r) 'raw)
          (= (or (code-ret-width r) -1) 8))]))

(define (boundary-entry-diagnostics e export)
  (define ds '())
  (define (add! fmt . args)
    (set! ds (cons (diag e (apply format fmt args)) ds)))
  (cond
    [(not export)
     (add! "boundary entry ~a has no matching rt export"
           (boundary-entry-symbol e))]
    [(not (eq? (export-kind export) 'code))
     (add! "boundary entry ~a resolves to a ~a export, expected code"
           (boundary-entry-symbol e) (export-kind export))]
    [else
     (define abi (export-abi export))
     (cond
       [(not (code-abi? abi))
        (add! "boundary entry ~a rt export has no code ABI"
              (boundary-entry-symbol e))]
       [else
        (define args (boundary-entry-args e))
        (define state-param (boundary-entry-state-param e))
        (define params (code-abi-params abi))
        (define expected-count
          (if (eq? state-param #f) (length args) (add1 (length args))))
        (unless (= expected-count (length params))
          (add! "boundary entry ~a expects ~a rt params (~a args + ~a state slot), got ~a"
                (boundary-entry-symbol e)
                expected-count (length args) (if (eq? state-param #f) 0 1)
                (length params)))
        (when (and (integer? state-param)
                   (>= state-param (length params)))
          (add! "boundary entry ~a state-param index ~a is out of range for ~a rt params"
                (boundary-entry-symbol e) state-param (length params)))
        (define state-index state-param)
        (when (and (= expected-count (length params))
                   (or (not (integer? state-index))
                       (< state-index (length params))))
          (for ([p (in-list params)] [i (in-naturals)])
            (unless (param-raw8? p)
              (add! "boundary entry ~a rt param ~a must be raw width 8"
                    (boundary-entry-symbol e) i)))
          (when (integer? state-index)
            (define sp (list-ref params state-index))
            (unless (param-raw8? sp)
              (add! "boundary entry ~a state-param ~a must be raw width 8"
                    (boundary-entry-symbol e) state-index)))
          ;; User args map to the remaining RT params in order.
          (define user-indices
            (for/list ([i (in-range (length params))]
                       #:unless (equal? i state-index))
              i))
          (for ([c (in-list args)]
                [i (in-list user-indices)]
                [argn (in-naturals)])
            (define p (list-ref params i))
            (unless (param-raw8? p)
              (add! "boundary entry ~a arg ~a (rt param ~a, conversion ~a) requires raw width 8"
                    (boundary-entry-symbol e) argn i c))))
        (define conversion (boundary-entry-ret e))
        (unless (ret-compatible? conversion (code-abi-ret abi))
          (add! "boundary entry ~a ret conversion ~a is incompatible with rt ret ~s"
                (boundary-entry-symbol e) conversion (code-abi-ret abi)))]
       )])
  (reverse ds))

(define (boundary-manifest-diagnostics manifest exports)
  (validate-scheme-boundary-manifest manifest)
  (unless (list? exports)
    (raise-arguments-error 'boundary-manifest
                           "rt exports must be a list" "exports" exports))
  (define table (make-hash))
  (for ([e (in-list exports)])
    (define key (chain-key (export-symbol e)))
    (unless (hash-has-key? table key)
      (hash-set! table key e)))
  (append*
   (for/list ([entry (in-list (scheme-boundary-manifest-entries manifest))])
     (define key (chain-key (boundary-entry-symbol entry)))
     (boundary-entry-diagnostics entry (hash-ref table key #f)))))

;; ---------------------------------------------------------------------------
;; printable round-trip

(define (scheme-boundary-manifest->string m)
  (validate-scheme-boundary-manifest m)
  (with-output-to-string (lambda () (write m))))

(define (string->scheme-boundary-manifest str)
  (define in (open-input-string str))
  (define datum (read in))
  (when (eof-object? datum)
    (raise-arguments-error 'boundary-manifest "empty manifest"))
  (define trailing (read in))
  (unless (eof-object? trailing)
    (raise-arguments-error 'boundary-manifest
                           "trailing datum after manifest" "datum" trailing))
  (validate-scheme-boundary-manifest datum))
