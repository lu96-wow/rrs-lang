#lang racket/base

;; State layout golden test.
;;
;; Verifies that the declarative layout tables are the single source for:
;;   - Racket-side layout constants and their printable registry;
;;   - the frozen cross-world raw layout owned by rt/compiler/core/rt-abi.rkt;
;;   - the generated rt-language ABI modules value-abi.rt / state-abi.rt;
;;   - compile-time expansion of the generated zero-arg macros in the rt
;;     frontend/compiler.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/list
         racket/path
         racket/runtime-path
         "../compiler/layout.rkt"
         "../compiler/layout-runtime.rkt"
         "../../../rt/compiler/core/rt-abi.rkt"
         "../../../rt/compiler/core/api.rkt"
         "../../../rt/compiler/driver/driver.rkt")

(define-runtime-path here ".")
(define rebuild-root (simplify-path (build-path here 'up 'up 'up)))

;; ---------------------------------------------------------------------------
;; registry integrity

(define registry-names (map car state-layout-constants))
(check-equal? (length registry-names) (length (remove-duplicates registry-names)))
(define registry-table
  (for/hash ([p (in-list state-layout-constants)]) (values (car p) (cdr p))))

(define value-abi-names (map car value-abi-constants))
(define state-abi-names (map car state-abi-constants))
(check-equal? (length value-abi-names) (length (remove-duplicates value-abi-names)))
(check-equal? (length state-abi-names) (length (remove-duplicates state-abi-names)))
(check-equal? (length (append value-abi-names state-abi-names))
              (length (remove-duplicates (append value-abi-names state-abi-names))))

(for ([p (in-list (append value-abi-constants state-abi-constants))])
  (define name (car p))
  (define value (cdr p))
  (define layout-name
    (let ([r (assq name
                   '((imm-false . scheme-imm-false)
                     (imm-true . scheme-imm-true)
                     (imm-null . scheme-imm-null)
                     (imm-eof . scheme-imm-eof)
                     (imm-undefined . scheme-imm-undefined)
                     (imm-unspecified . scheme-imm-unspecified)
                     (imm-tombstone . scheme-imm-tombstone)
                     (imm-zero . scheme-fixnum-zero)
                     (imm-one . scheme-fixnum-one)
                     (fixnum-tag . scheme-fixnum-tag)
                     (char-tag . scheme-char-tag)
                     (immediate-tag . scheme-immediate-tag)
                     (tag-bits . scheme-tag-bits)
                     (tag-mask . scheme-tag-mask)))])
      (if r (cdr r) name)))
  (check-true (hash-has-key? registry-table layout-name)
              (format "layout registry missing ABI constant ~a" name))
  (check-equal? (hash-ref registry-table layout-name) value
                (format "ABI/layout mismatch for ~a" name)))

;; ---------------------------------------------------------------------------
;; block validation: alignment, bounds, aliases, rt-owned slot agreement

(define (check-block label size offsets)
  (check-true (> size 0))
  (check-equal? (modulo size 8) 0 (format "~a size not 8B aligned" label))
  (define seen-offsets (make-hash))
  (for ([p (in-list offsets)])
    (define name (car p))
    (define off (cdr p))
    (check-true (and (exact-nonnegative-integer? off) (< off size))
                (format "~a field ~a offset ~a out of range" label name off))
    (check-equal? (modulo off 8) 0
                  (format "~a field ~a offset ~a not 8B aligned" label name off))
    (hash-set! seen-offsets off #t))
  ;; Trailing padding (for example world-context's final 8B pad) is allowed;
  ;; fields themselves must stay aligned and in range.
  (void seen-offsets))

(check-block 'boundary-state boundary-state-size boundary-state-offsets)
(check-block 'world-context world-context-size world-context-offsets)
(check-block 'init-desc init-desc-size init-desc-offsets)
(check-block 'runtime-state runtime-state-size runtime-state-offsets)

;; Frozen cross-world sizes are owned by rt-abi.rkt and derived here.
(check-equal? world-context-size rt-context-size)
(check-equal? init-desc-size rt-init-desc-size)

;; rt-owned context slots are derived, and scheme extensions do not overlap.
(for ([p (in-list '((wc-rt-seg . rt-seg)
                    (wc-rt-slim . rt-slim)
                    (wc-rt-sfp . rt-sfp)
                    (wc-rt-arena-lim . rt-arena-lim)
                    (wc-rt-arena-ap . rt-arena-ap)))])
  (check-equal? (world-context-offset (car p))
                (rt-context-offset (cdr p))
                (format "world-context rt slot mismatch for ~a" (car p))))
(define rt-offset-set
  (for/hash ([p (in-list rt-context-offsets)]) (values (cdr p) #t)))
(for ([p (in-list world-context-offsets)]
      #:unless (memq (car p) '(wc-rt-seg wc-rt-slim wc-rt-sfp
                               wc-rt-arena-lim wc-rt-arena-ap)))
  (check-false (hash-has-key? rt-offset-set (cdr p))
               (format "world-context field ~a overlaps rt-owned slot at ~a"
                       (car p) (cdr p))))

;; Every frozen init-desc slot is covered by a scheme init-desc alias.
(define idesc-offset-set
  (for/hash ([p (in-list init-desc-offsets)]) (values (cdr p) #t)))
(for ([p (in-list rt-init-desc-offsets)])
  (check-true (hash-has-key? idesc-offset-set (cdr p))
              (format "init-desc slot ~a (~a) not covered by idesc aliases"
                      (car p) (cdr p))))

;; ---------------------------------------------------------------------------
;; generated rt ABI modules must match generator output byte-for-byte

(for ([entry (in-list (runtime-abi-sources))])
  (define rel (car entry))
  (define expected (cdr entry))
  (define path (build-path rebuild-root rel))
  (check-true (file-exists? path)
              (format "generated ABI file missing: ~a" rel))
  (check-equal? (file->string path) expected
                (format "generated ABI file drifted (run layout-runtime.rkt): ~a"
                        rel)))

;; Runtime value modules must consume the generated ABI instead of defining
;; their own immediates.
(for ([rel '("scheme/runtime/objects.rt"
             "scheme/runtime/numbers.rt"
             "scheme/runtime/hash.rt")])
  (define text (file->string (build-path rebuild-root rel)))
  (check-false (regexp-match? #rx"[(]define-syntax[ \t]+(imm-|char-tag|type-)"
                              text)
               (format "runtime module ~a defines ABI constants locally" rel)))

;; ---------------------------------------------------------------------------
;; frozen layout spot checks

(check-equal? boundary-state-size 64)
(check-equal? (boundary-state-offset 'bs-live-map) 0)
(check-equal? (boundary-state-offset 'bs-ctx) 8)
(check-equal? world-context-size 208)
(check-equal? (world-context-offset 'wc-scheme-runtime-state) 160)
(check-equal? (world-context-offset 'wc-boundary-state) 192)
(check-equal? (world-context-offset 'wc-scheme-stack-size) 184)
(check-equal? init-desc-size 176)
(check-equal? (init-desc-offset 'idesc-scheme-snapshot-arena-end) 168)
(check-equal? runtime-state-size 64)
(check-equal? (runtime-state-offset 'state-snapshot-free-list) 56)
(check-equal? continuation-size 96)
(check-equal? prompt-size 80)
(check-equal? winder-size 40)
(check-equal? mark-size 32)
(check-equal? pair-size 24)
(check-equal? pair-car-off 8)
(check-equal? pair-cdr-off 16)
(check-equal? hash-handle-size 24)
(check-equal? hash-storage-entries-off 24)
(check-equal? hash-entry-size 16)
(check-equal? scheme-imm-tombstone 51)
(check-equal? segment-flag-bottom 1)
(check-equal? segment-flag-frozen 2)
(check-equal? snapshot-default-flags 3)
(check-equal? snapshot-reserved0-off 48)
(check-equal? snapshot-reserved1-off 56)

;; ---------------------------------------------------------------------------
;; the rt compiler expands generated macros into compile-time constants

(define value-abi-text
  (file->string (build-path rebuild-root "scheme" "runtime" "value-abi.rt")))
(define state-abi-text
  (file->string (build-path rebuild-root "scheme" "state" "runtime"
                            "state-abi.rt")))

(define demo-source
  (string-append
   "(module state-abi-check rt\n"
   "  (require scheme.value.abi scheme.state.abi)\n"
   "  (define (main) s64\n"
   "    (return (+ (bs-size) (wc-size) (idesc-size) (state-size)\n"
   "               (imm-tombstone) (tag-mask) (pair-car-off)\n"
   "               (hash-entry-size))))\n"
   "  (provide main))\n"
   value-abi-text
   state-abi-text))
(define compiled (compile-rt-source demo-source 'state-abi-check.rt))
(check-true (compilation? compiled))
(define main-fun
  (findf (lambda (f) (equal? (core-fun-label f) '(state-abi-check main)))
         (core-module-funs (compilation-core-module compiled))))
(check-not-false main-fun)
(define ret-term (core-block-term (car (core-fun-blocks main-fun))))
(check-equal? (core-instr-op ret-term) 'ret)
(define ret-arg (car (core-instr-args ret-term)))
(check-true (core-operand-imm? ret-arg))
(check-equal? (core-operand-imm-value ret-arg)
              (+ boundary-state-size world-context-size
                 init-desc-size runtime-state-size
                 scheme-imm-tombstone scheme-tag-mask pair-car-off
                 hash-entry-size))

(printf "tests/state/layout-golden: ok\n")
