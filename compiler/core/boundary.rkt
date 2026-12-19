#lang racket/base

(require racket/list
         racket/string
         "../common/sexp.rkt"
         "../common/diagnostic.rkt"
         "ir.rkt"
         "frame.rkt"
         "types.rkt")


;; Compiler-managed scheme -> rt boundary ABI constants.
;;
;; The boundary does not use a fixed argument mailbox: the scheme compiler
;; builds an ordinary rt frame at the fixed rt stack base, writes raw operands
;; directly into the rt callee's frame-layout parameter slots, saves the
;; per-call state in a frame-local `boundary-state` slot, switches x23..x27 to
;; the rt world through the per-process context (`x22 ctx`), and jumps to the
;; rt entry.  The rt frame return address is the scheme call-site return label;
;; that label restores the scheme world state and leaves x10 (rv) intact.
;;
;; `world-context` remains the per-process state/GC context (192B, frozen
;; offsets in design/scheme-v1.md §3.1), addressed through fixed register
;; `x22 ctx`; per-call live-map/saved state lives in frame-local boundary-state.

(provide boundary-context-label
         boundary-rt-stack-label
         boundary-rt-stack-end-label
         boundary-rt-arena-label
         boundary-rt-arena-end-label
         boundary-context-size
         boundary-rt-stack-size
         boundary-rt-arena-size
         boundary-state-size
         boundary-state-offsets
         boundary-state-offset
         boundary-state-type
         world-context-offset
         init-desc-offsets init-desc-offset init-desc-size
         boundary-entry-label
         boundary-label->entry-name
         boundary-entry? make-boundary-entry
         boundary-entry-name boundary-entry-params
         boundary-entry-ret boundary-entry-flags
         boundary-scheme-type?
         boundary-param-type?
         boundary-arg-shape? boundary-sig-valid?
         boundary-flags-valid?
         boundary-entry-find
         rt-abi-export?
         rt-abi-exports
         rt-abi-export-name
         rt-abi-export-label
         rt-abi-export-frame-size
         rt-abi-export-params
         rt-abi-export-ret
         rt-abi-export-flags
         intrinsic-boundary-export
         validate-boundary-entries)

(define boundary-context-label 'world-context)
(define boundary-rt-stack-label 'rt-stack)
(define boundary-rt-stack-end-label 'rt-stack-end)
(define boundary-rt-arena-label 'rt-arena)
(define boundary-rt-arena-end-label 'rt-arena-end)

(define boundary-context-size 192)
(define boundary-rt-stack-size 16384)
(define boundary-rt-arena-size 16384)

;; Per-call-site boundary state allocated as a raw aggregate slot in the
;; scheme caller frame.  Its address is passed as the trailing hidden raw
;; parameter of every rt boundary entry.  The slot lifetime is exactly the
;; scheme activation; no heap allocation/free is needed.
(define boundary-state-size 64)
(define boundary-state-type '(array (bnum 64 #f) 8))
(define boundary-state-offsets
  '((live-map . 0)
    (ctx . 8)
    (scheme-seg . 16)
    (scheme-slim . 24)
    (scheme-sfp . 32)
    (scheme-heap-lim . 40)
    (scheme-heap-ap . 48)
    (reserved . 56)))

(define (boundary-state-offset key)
  (define p (assq key boundary-state-offsets))
  (unless p
    (raise-arguments-error 'boundary-state "unknown boundary-state field"
                           "key" key))
  (cdr p))

;; Frozen world-context offsets (scheme-v1 §3.1).
(define world-context-offsets
  '((scheme-seg . 0)
    (scheme-slim . 8)
    (scheme-sfp . 16)
    (scheme-heap-lim . 24)
    (scheme-heap-ap . 32)
    (scheme-live-map . 40)
    (rt-seg . 48)
    (rt-slim . 56)
    (rt-sfp . 64)
    (rt-arena-lim . 72)
    (rt-arena-ap . 80)
    (scheme-resume . 88)
    (rt-entry . 96)
    (rt-rv . 104)
    (argc . 112)
    (flags . 120)
    (rt-desc . 128)
    (scheme-code-map . 136)
    (scheme-underflow-entry . 144)
    (scheme-global-roots . 152)
    (scheme-runtime-state . 160)
    (scheme-stack-a . 168)
    (scheme-stack-b . 176)
    (scheme-stack-size . 184)))

(define (world-context-offset key)
  (define p (assq key world-context-offsets))
  (unless p
    (raise-arguments-error 'boundary-context "unknown world-context field"
                           "key" key))
  (cdr p))

;; Frozen raw-word `init-desc` layout (emitted in boundary-rodata).  All pointer
;; fields are absolute labels resolved by the linker; rt world init reads this
;; table instead of referring to scheme/rt data labels directly.
(define init-desc-size 176)
(define init-desc-offsets
  '((entry-world . 0)
    (entry . 8)
    (context . 16)
    (scheme-runtime-state . 24)
    (scheme-code-map . 32)
    (scheme-underflow-entry . 40)
    (scheme-global-roots . 48)
    (scheme-seg-arena . 56)
    (scheme-seg-arena-end . 64)
    (scheme-heap-a . 72)
    (scheme-heap-a-end . 80)
    (scheme-heap-b . 88)
    (scheme-heap-b-end . 96)
    (scheme-halt . 104)
    (rt-stack . 112)
    (rt-stack-end . 120)
    (rt-arena . 128)
    (rt-arena-end . 136)
    (scheme-seg-ap . 144)
    (scheme-seg-lim . 152)
    (scheme-snapshot-arena . 160)
    (scheme-snapshot-arena-end . 168)))

(define (init-desc-offset key)
  (define p (assq key init-desc-offsets))
  (unless p
    (raise-arguments-error 'boundary 'unknown-init-desc-field "key" key))
  (cdr p))

;; Internal entry-name convention: the last `/` separates the module path
;; symbol from the function name.  `rt.demo/inc` names the rt function with
;; core label `(rt.demo inc)`.  A plain name `foo` names `(foo)`.
(define (boundary-entry-label entry-name)
  (define s (symbol->string entry-name))
  (cond
    ;; Absolute file path module paths serialize as `//var/.../file.ext/fn`;
    ;; reconstruct the canonical path-list label `(/ var ... file.ext fn)`.
    [(string-prefix? s "//")
     (define parts
       (for/list ([p (in-list (string-split s "/"))]
                  #:unless (string=? p ""))
         (string->symbol p)))
     (unless (pair? parts)
       (raise-arguments-error 'boundary "bad absolute boundary entry name"
                              "name" entry-name))
     (cons '/ parts)]
    [else
     (define slash (for/fold ([idx #f]) ([i (in-naturals)]
                                         [ch (in-string s)])
                     (if (char=? ch #\/) i idx)))
     (cond
       [slash
        (list (string->symbol (substring s 0 slash))
              (string->symbol (substring s (add1 slash))))]
       [else (list (string->symbol s))])]))


;; ---------------------------------------------------------------------------
;; boundary manifest (scheme-facing conversion declarations)

;; Scheme-facing boundary value types.  `raw` is an opaque 8-byte word;
;; `fixnum`/`boolean` are converted to/from raw scalar/word by the scheme
;; compiler; `addr` is currently the same raw word as `raw` (low tag 000
;; heap/immobile pointer values pass unchanged); `void` is result-only.
(define boundary-scheme-types '(fixnum boolean raw addr void))
(define boundary-param-types '(fixnum boolean raw addr))

(define (boundary-scheme-type? x)
  (and (memq x boundary-scheme-types) #t))

(define (boundary-param-type? x)
  (and (memq x boundary-param-types) #t))

;; `boundary-call` signature entries are raw scalar shapes `(raw 8)` (also
;; widths 1/2/4 when a future rt entry uses a narrower slot).  Value-level
;; conversions happen in lowering; the core IR only carries the raw rt shape.
(define (boundary-arg-shape? x)
  (and (pair? x)
       (null? (cddr x))
       (eq? (car x) 'raw)
       (memv (cadr x) '(1 2 4 8))
       #t))

(define (boundary-sig-valid? x)
  (and (list? x) (andmap boundary-arg-shape? x)))

;; Boundary flags are a small closed set: `may-gc?` publishes this call's
;; return-point live-map into boundary-state+0; `leaf` skips that write.
(define (boundary-flags-valid? x)
  (and (list? x)
       (andmap symbol? x)
       (andmap (lambda (f) (memq f '(leaf may-gc?))) x)
       (not (and (memq 'leaf x) (memq 'may-gc? x)))
       #t))

(define (boundary-entry? x) (tagged-list? x 'boundary-entry))
(define (make-boundary-entry name params ret [flags '()])
  (list 'boundary-entry
        (list 'name name)
        (list 'params params)
        (list 'ret ret)
        (list 'flags flags)))
(define (boundary-entry-name e) (tagged-field e 'name))
(define (boundary-entry-params e) (tagged-field e 'params))
(define (boundary-entry-ret e) (tagged-field e 'ret))
(define (boundary-entry-flags e) (tagged-field e 'flags))

(define (boundary-entry-find entries name)
  (findf (lambda (e)
           (and (boundary-entry? e)
                (eq? (boundary-entry-name e) name)))
         entries))

(define (boundary-label->entry-name label)
  (define parts (cond
                  [(symbol? label) (list (symbol->string label))]
                  [(list? label) (map (lambda (p)
                                        (if (symbol? p)
                                            (symbol->string p)
                                            (format "~a" p)))
                                      label)]
                  [else (list (format "~a" label))]))
  (string->symbol (string-join parts "/")))

;; ---------------------------------------------------------------------------
;; rt world ABI exports (compile-time descriptor; no runtime table required)

(define (rt-abi-export? x) (tagged-list? x 'rt-abi-export))
(define (make-rt-abi-export name label frame-size params ret flags)
  (list 'rt-abi-export
        (list 'name name)
        (list 'label label)
        (list 'frame-size frame-size)
        (list 'params params)
        (list 'ret ret)
        (list 'flags flags)))
(define (rt-abi-export-name e) (tagged-field e 'name))
(define (rt-abi-export-label e) (tagged-field e 'label))
(define (rt-abi-export-frame-size e) (tagged-field e 'frame-size))
(define (rt-abi-export-params e) (tagged-field e 'params))
(define (rt-abi-export-ret e) (tagged-field e 'ret))
(define (rt-abi-export-flags e) (tagged-field e 'flags))

(define (abi-param-descriptor p)
  (define off (cadr p))
  (define kind (caddr p))
  (define width (cadddr p))
  (list 'param (list 'offset off) (list 'kind kind) (list 'width width)))

(define (abi-ret-descriptor ret)
  (cond
    [(or (eq? ret 'void) (eq? ret 'never))
     (list 'ret (list 'kind 'void) (list 'width 0))]
    [(type-aggregate? ret)
     (list 'ret (list 'kind 'agg) (list 'width (type-size ret)))]
    [else
     (list 'ret (list 'kind 'raw) (list 'width (type-width ret)))]))

;; One descriptor per rt (non-scheme) function, in final module order.
(define (rt-abi-exports module frame-map #:boundaries [boundaries '()])
  (for/list ([f (in-list (core-module-funs module))]
             #:unless (core-fun-scheme? f))
    (define label (core-fun-label f))
    (define layout (frame-map-layout frame-map label))
    (unless layout
      (error 'rt-abi-exports "missing frame layout for ~a" label))
    (define name (boundary-label->entry-name label))
    (define be (boundary-entry-find boundaries name))
    (make-rt-abi-export
     name
     label
     (frame-layout-size layout)
     (map abi-param-descriptor (frame-layout-params layout))
     (abi-ret-descriptor (core-fun-ret f))
     (if be (boundary-entry-flags be) '()))))

;; Compiler-internal boundary entries whose ABI is frozen by the scheme
;; runtime module contract (used when a backend test emits asm without linking
;; the rt runtime world).  The linked image still needs the real rt function.
(define (intrinsic-boundary-export target-label)
  (cond
    [(equal? target-label '(scheme.gc gc-collect-boundary))
     (make-rt-abi-export
      'scheme.gc/gc-collect-boundary
      '(scheme.gc gc-collect-boundary)
      32
      (list (list 'param (list 'offset 24) (list 'kind 'raw) (list 'width 8)))
      (list 'ret (list 'kind 'void) (list 'width 0))
      '())]
    [else #f]))

(define (abi-field x key)
  (define p (assq key (cdr x)))
  (and p (cadr p)))

(define (abi-param-width p) (abi-field p 'width))
(define (abi-param-kind p) (abi-field p 'kind))

;; Validate scheme-facing boundary declarations against the compiled rt world
;; ABI exports.  Returns printable diagnostics (never raises).
(define (validate-boundary-entries entries exports)
  (append*
   (for/list ([e (in-list entries)])
     (define name (boundary-entry-name e))
     (define export
       (findf (lambda (x) (eq? name (rt-abi-export-name x))) exports))
     (cond
       [(not export)
        (list (make-diagnostic*
               'driver
               (format "boundary entry ~a has no matching rt export" name)
               e #f #f #f))]
       [else
        (define params (boundary-entry-params e))
        (define rparams (rt-abi-export-params export))
        (define ret (boundary-entry-ret e))
        (define rret (rt-abi-export-ret export))
        (define ds '())
        (define (add! msg form) (set! ds (cons (make-diagnostic*
                                                'driver msg form #f #f #f)
                                               ds)))
        (unless (equal? (boundary-entry-label-of e) (rt-abi-export-label export))
          (add! (format "boundary entry ~a label mismatch: ~a vs ~a"
                        name (boundary-entry-label-of e)
                        (rt-abi-export-label export))
                e))
        (define expected-rparams (add1 (length params)))
        (unless (= expected-rparams (length rparams))
          (add! (format "boundary entry ~a expects ~a user params plus 1 hidden boundary-state param, rt export has ~a"
                        name (length params) (length rparams))
                e))
        (when (= expected-rparams (length rparams))
          (define hidden (list-ref rparams (sub1 (length rparams))))
          (unless (and (eq? (abi-field hidden 'kind) 'raw)
                       (equal? (abi-field hidden 'width) 8))
            (add! (format "boundary entry ~a last rt param must be hidden raw 8-byte boundary-state pointer"
                          name)
                  e)))
        (unless (boundary-scheme-type? ret)
          (add! (format "boundary entry ~a has bad result type ~a" name ret) e))
        (unless (boundary-flags-valid? (boundary-entry-flags e))
          (add! (format "boundary entry ~a has bad flags ~a"
                        name (boundary-entry-flags e))
                e))
        (for ([p (in-list params)] [i (in-naturals)])
          (unless (boundary-param-type? p)
            (add! (format "boundary entry ~a param ~a has bad type ~a"
                          name i p) e))
          (when (memq p '(fixnum))
            (define rp (list-ref-safe rparams i))
            (when (and rp (not (equal? (abi-param-width rp) 8)))
              (add! (format "boundary entry ~a fixnum param ~a needs 8-byte rt slot"
                            name i) e))))
        (when (and (eq? ret 'fixnum) (not (equal? (abi-field rret 'width) 8)))
          (add! (format "boundary entry ~a fixnum result needs 8-byte rt return"
                        name) e))
        (reverse ds)]))))

(define (boundary-entry-label-of e)
  (boundary-entry-label (boundary-entry-name e)))

(define (list-ref-safe xs i)
  (and (>= i 0) (< i (length xs)) (list-ref xs i)))
