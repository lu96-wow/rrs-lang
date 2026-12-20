#lang racket/base

;; Lowering for compiler-managed scheme -> rt boundary calls.
;;
;; Direct scheme calls to imported rt functions use the L2 boundary manifest
;; (`boundary-entry` symbol/args/ret/state-param/flags).  Built-in runtime
;; helper calls use the same shape from `boundary/helpers.rkt` and emit the
;; same raw boundary-call core instruction.

(provide lower-boundary!
         emit-runtime-helper-call!
         emit-runtime-call!)

(require racket/list
         racket/string
         "../../../rt/compiler/core/api.rkt"
         "../datum.rkt"
         "../names.rkt"
         "../errors.rkt"
         "../objects.rkt"
         "../boundary/manifest.rkt"
         "../boundary/helpers.rkt"
         "state.rkt")

(define (convert-boundary-arg! st slot ty src name)
  (case ty
    [(raw addr) (core-s slot)]
    [(fixnum) (raw-arg! st slot 'fixnum)]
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
  (validate-boundary-entry be)
  (unless (or (equal? flags '(leaf)) (equal? flags '(may-gc?)))
    (scheme-fail 'scheme-lower "boundary flags must be (leaf) or (may-gc?)"
                 (boundary-entry-symbol be) src))
  flags)

;; ---------------------------------------------------------------------------
;; generic compiler-managed runtime boundary call used by built-in object,
;; number, hash and symbol primitives.

(define (raw-fixnum-operand! st op)
  (define v (ensure-vreg! st op val-type 'value "rt-fixnum"))
  (define raw (new-vreg! st raw-type 'raw "rt-fixnum-raw"))
  (emit! st 'binop #f 'sar (core-v raw) v (core-i scheme-tag-bits))
  (core-v raw))

(define (raw-boolean-operand! st op)
  (define v (ensure-vreg! st op val-type 'value "rt-bool"))
  (define raw (new-vreg! st raw-type 'raw "rt-bool-raw"))
  (emit! st 'cmp #f 'ne (core-v raw) v (core-i scheme-imm-false))
  (core-v raw))

(define (convert-runtime-arg! st op ty entry-name)
  (case ty
    [(raw addr) op]
    [(fixnum) (raw-fixnum-operand! st op)]
    [(boolean) (raw-boolean-operand! st op)]
    [else
     (scheme-fail 'scheme-lower
                  (format "unsupported runtime boundary parameter type: ~a"
                          ty)
                  entry-name #f)]))

;; Emit a boundary call whose ABI (conversions, state-param index and flags)
;; comes exclusively from the Scheme-owned runtime helper manifest.
(define (emit-runtime-helper-call! st entry-name arg-ops [dst-slot #f])
  (define be (runtime-helper-find entry-name))
  (unless (boundary-entry? be)
    (scheme-fail 'scheme-lower
                 (format "unknown runtime helper: ~a" entry-name)
                 entry-name #f))
  (define flags (boundary-validated-flags be entry-name))
  (define param-types (boundary-entry-args be))
  (unless (= (length arg-ops) (length param-types))
    (scheme-fail 'scheme-lower
                 (format "runtime helper ~a expects ~a arguments, got ~a"
                         entry-name (length param-types) (length arg-ops))
                 entry-name #f))
  (when (equal? flags '(may-gc?))
    (emit-safepoint! st))
  (define converted
    (for/list ([op (in-list arg-ops)] [ty (in-list param-types)])
      (convert-runtime-arg! st op ty entry-name)))
  (define state-slot (ensure-alloc-boundary-state-slot! st))
  (define ret-label (fresh-ret! st))
  (define sig (for/list ([_ (in-list converted)]) '(raw 8)))
  (define entry-label (boundary-entry-symbol be))
  (define state-param (boundary-entry-state-param be))
  (define ret-ty (boundary-entry-ret be))
  (define (call! dst)
    (apply emit! st 'boundary-call #f dst
           (core-c entry-label) sig flags (core-i state-param)
           (core-s state-slot)
           (append converted (list ret-label))))
  (case ret-ty
    [(void)
     (call! #f)
     (core-i scheme-imm-unspecified)]
    [(raw addr)
     (define result-slot (or dst-slot (new-temp-slot! st 'rt-result)))
     (call! (core-s result-slot))
     (core-s result-slot)]
    [(fixnum)
     (define raw-id (new-vreg! st raw-type 'raw "rt-ret-fixnum"))
     (call! (core-v raw-id))
     (define tagged (tag-fixnum! st (core-v raw-id)))
     (define result-slot (or dst-slot (new-temp-slot! st 'rt-result)))
     (store-slot! st result-slot tagged)
     (core-s result-slot)]
    [(boolean)
     (define raw-id (new-vreg! st raw-type 'raw "rt-ret-bool"))
     (call! (core-v raw-id))
     (define tagged (tag-bool! st (core-v raw-id)))
     (define result-slot (or dst-slot (new-temp-slot! st 'rt-result)))
     (store-slot! st result-slot tagged)
     (core-s result-slot)]
    [else
     (scheme-fail 'scheme-lower
                  (format "unsupported runtime boundary result type: ~a"
                          ret-ty)
                  entry-name #f)]))

;; Transitional wrapper kept while lowering call sites still spell out the
;; expected ret/param/flags.  Those declarations are only assertions: the
;; manifest entry above is authoritative and emitted IR always uses it.
(define (emit-runtime-call! st entry-name arg-ops param-types ret-ty
                            [dst-slot #f]
                            [flags '(leaf)])
  (define be (runtime-helper-find entry-name))
  (unless (boundary-entry? be)
    (scheme-fail 'scheme-lower
                 (format "unknown runtime helper: ~a" entry-name)
                 entry-name #f))
  (unless (equal? (boundary-entry-args be) param-types)
    (scheme-fail 'scheme-lower
                 (format "runtime helper ~a arg ABI ~a disagrees with manifest ~a"
                         entry-name param-types (boundary-entry-args be))
                 entry-name #f))
  (unless (eq? (boundary-entry-ret be) ret-ty)
    (scheme-fail 'scheme-lower
                 (format "runtime helper ~a ret ABI ~a disagrees with manifest ~a"
                         entry-name ret-ty (boundary-entry-ret be))
                 entry-name #f))
  (unless (equal? (boundary-entry-flags be) flags)
    (scheme-fail 'scheme-lower
                 (format "runtime helper ~a flags ~a disagree with manifest ~a"
                         entry-name flags (boundary-entry-flags be))
                 entry-name #f))
  (emit-runtime-helper-call! st entry-name arg-ops dst-slot))

(define (lower-boundary! ctx env st e arg-slots)
  ;; Compiler-managed scheme -> rt call.  The L2 boundary manifest supplies
  ;; per-argument/result conversions, explicit state-param index and flags.
  (define entry-symbol (s-boundary-entry e))
  (define src (s-boundary-src e))
  (define be (boundary-entry-find (lstate-boundaries st) entry-symbol))
  (unless (boundary-entry? be)
    (scheme-fail 'scheme-lower
                 (format "no boundary declaration for entry: ~a" entry-symbol)
                 entry-symbol src))
  (define param-types (boundary-entry-args be))
  (unless (= (length arg-slots) (length param-types))
    (scheme-fail 'scheme-lower
                 (format "boundary ~a expects ~a arguments, got ~a"
                         entry-symbol (length param-types) (length arg-slots))
                 entry-symbol src))
  (define boundary-state-slot
    (new-slot! st 'raw "boundary-state" boundary-state-type))
  (define flags (boundary-validated-flags be src))
  ;; Only may-gc? calls can trigger collection at the boundary slow path, so
  ;; only they publish a return-point live-map/safepoint.  Leaf calls still
  ;; save/restore the per-call boundary-state raw slot, but skip live-map
  ;; publication as declared by L2 flags.
  (when (equal? flags '(may-gc?))
    (emit-safepoint! st))
  (define arg-ops
    (for/list ([slot (in-list arg-slots)]
               [ty (in-list param-types)])
      (convert-boundary-arg! st slot ty src entry-symbol)))
  (define ret-label (fresh-ret! st))
  (define sig (for/list ([_ (in-list arg-ops)]) '(raw 8)))
  (define state-param (boundary-entry-state-param be))
  (define ret-ty (boundary-entry-ret be))
  (define entry-label (boundary-entry-symbol be))
  (define (call! dst)
    (apply emit! st 'boundary-call #f dst
           (core-c entry-label) sig flags (core-i state-param)
           (core-s boundary-state-slot)
           (append arg-ops (list ret-label))))
  (case ret-ty
    [(void)
     (call! #f)
     (core-i scheme-imm-unspecified)]
    [(raw addr)
     (define result-slot (new-temp-slot! st 'rt-call-result))
     (call! (core-s result-slot))
     (core-s result-slot)]
    [(fixnum)
     (define raw-id (new-vreg! st raw-type 'raw "rt-ret-fixnum"))
     (call! (core-v raw-id))
     (tag-fixnum! st (core-v raw-id))]
    [(boolean)
     (define raw-id (new-vreg! st raw-type 'raw "rt-ret-bool"))
     (call! (core-v raw-id))
     (tag-bool! st (core-v raw-id))]
    [else
     (scheme-fail 'scheme-lower
                  (format "unsupported boundary result type: ~a" ret-ty)
                  entry-symbol src)]))
