#lang racket/base

;; Lowering for compiler-managed scheme -> rt boundary calls (`%rt-call`).
;;
;; The scheme-facing `boundary-entry` manifest supplies argument/result value
;; conversions.  Raw rt frame offsets, widths, and the trailing hidden
;; boundary-state parameter are resolved by the core boundary emitter from
;; `rt-abi-export` / frame-layout metadata.

(provide lower-boundary!)

(require racket/list
         "../../../core/api.rkt"
         "../datum.rkt"
         "../names.rkt"
         "../errors.rkt"
         "state.rkt")

(define (convert-boundary-arg! st slot ty src name)
  (case ty
    [(raw addr)
     (core-s slot)]
    [(fixnum)
     (raw-arg! st slot 'fixnum)]
    [(boolean)
     (define v (load-slot! st slot val-type 'value "boundary-bool"))
     (define raw (new-vreg! st raw-type 'raw "boundary-bool-raw"))
     (emit! st 'cmp #f 'ne (core-v raw) v (core-i scheme-imm-false))
     (core-v raw)]
    [else
     (scheme-fail 'scheme-lower
                  (format "unsupported boundary parameter type: ~a" ty)
                  name src)]))

(define (boundary-validated-flags be src)
  (define flags (boundary-entry-flags be))
  (unless (and (list? flags) (andmap symbol? flags))
    (scheme-fail 'scheme-lower "boundary flags must be a symbol list"
                 (boundary-entry-name be) src))
  (for ([f (in-list flags)])
    (unless (memq f '(leaf may-gc?))
      (scheme-fail 'scheme-lower
                   (format "unknown boundary flag: ~a" f)
                   (boundary-entry-name be) src)))
  (when (and (memq 'leaf flags) (memq 'may-gc? flags))
    (scheme-fail 'scheme-lower
                 "boundary entry cannot be both leaf and may-gc?"
                 (boundary-entry-name be) src))
  (if (pair? flags) flags (list 'may-gc?)))

(define (lower-boundary! ctx env st e arg-slots)
  ;; Compiler-managed scheme -> rt call.  The scheme-facing boundary manifest
  ;; supplies per-argument conversions and the result conversion; raw rt ABI
  ;; widths/frame offsets are validated against rt-abi-export and consumed by
  ;; the emitter.
  (define entry-name (s-boundary-entry e))
  (define src (s-boundary-src e))
  (define be (boundary-entry-find (lstate-boundaries st) entry-name))
  (unless (boundary-entry? be)
    (scheme-fail 'scheme-lower
                 (format "no boundary declaration for entry: ~a" entry-name)
                 entry-name src))
  (define param-types (boundary-entry-params be))
  (unless (= (length arg-slots) (length param-types))
    (scheme-fail 'scheme-lower
                 (format "boundary ~a expects ~a arguments, got ~a"
                         entry-name (length param-types) (length arg-slots))
                 entry-name src))
  (define boundary-state-slot
    (new-slot! st 'raw "boundary-state" boundary-state-type))
  (emit-safepoint! st)
  (define arg-ops
    (for/list ([slot (in-list arg-slots)]
               [ty (in-list param-types)])
      (convert-boundary-arg! st slot ty src entry-name)))
  (define ret-label (fresh-ret! st))
  (define sig (for/list ([_ (in-list arg-ops)]) '(raw 8)))
  (define flags (boundary-validated-flags be src))
  (define ret-ty (boundary-entry-ret be))
  (define entry-label (boundary-entry-label entry-name))
  (case ret-ty
    [(void)
     (apply emit! st 'boundary-call #f #f
            (core-c entry-label) sig flags (core-s boundary-state-slot)
            (append arg-ops (list ret-label)))
     (core-i scheme-imm-unspecified)]
    [(raw addr)
     (define result-slot (new-temp-slot! st 'rt-call-result))
     (apply emit! st 'boundary-call #f
            (core-s result-slot)
            (core-c entry-label) sig flags (core-s boundary-state-slot)
            (append arg-ops (list ret-label)))
     (core-s result-slot)]
    [(fixnum)
     (define raw-id (new-vreg! st raw-type 'raw "rt-ret-fixnum"))
     (apply emit! st 'boundary-call #f
            (core-v raw-id)
            (core-c entry-label) sig flags (core-s boundary-state-slot)
            (append arg-ops (list ret-label)))
     (tag-fixnum! st (core-v raw-id))]
    [(boolean)
     (define raw-id (new-vreg! st raw-type 'raw "rt-ret-bool"))
     (apply emit! st 'boundary-call #f
            (core-v raw-id)
            (core-c entry-label) sig flags (core-s boundary-state-slot)
            (append arg-ops (list ret-label)))
     (tag-bool! st (core-v raw-id))]
    [else
     (scheme-fail 'scheme-lower
                  (format "unsupported boundary result type: ~a" ret-ty)
                  entry-name src)]))
