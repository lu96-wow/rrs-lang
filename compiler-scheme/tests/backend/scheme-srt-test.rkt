#lang racket/base

;; Srt (scheme runtime) compiler + scheme direct-call integration tests.
;;
;; Srt sources live in top-level runtime/srt/*.srt with srt module identity.
;; This test checks the compiled srt bundle, frame/arg metadata, source-name
;; aliases and scheme image integration.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/list
         racket/runtime-path
         racket/string
         racket/vector
         "../../abi/api.rkt"
         "../../backend/rv64/target.rkt"
         "../../srt/compile.rkt"
         "../../srt/pre-compile.rkt"
         "../../backend/scheme/compile.rkt"
         "../../frontend/reader.rkt"
         "../../driver.rkt"
         (prefix-in asm: "../../backend/rv64/asm.rkt")
         "../../../compiler/macro/expand-program.rkt"
         "../../../compiler/macro/model.rkt"
         (only-in "../../lang/scheme/frontend.rkt" parse-scheme-program))


;; ---------------------------------------------------------------------------
;; srt/abi.srt macros must mirror the scheme/raw ABI constants.

(define-runtime-path srt-abi-file "../../../runtime/srt/abi.srt")
(define abi-src (file->string srt-abi-file))
(define macro-constants
  (for/hash ([line (in-list (string-split abi-src "\n"))]
             #:when (regexp-match? #rx"^ +\\[\\(_ " line))
    (define m (regexp-match #rx"\\[\\(_ ([a-z0-9-]+)\\) (-?[0-9]+)\\]" line))
    (values (string->symbol (cadr m)) (string->number (caddr m)))))
(define expected-abi-constants
  (list
   (cons 'abi-scheme-frame-header-bytes abi-scheme-frame-header-bytes)
   (cons 'abi-scheme-frame-return-offset abi-scheme-frame-return-offset)
   (cons 'abi-scheme-frame-parent-offset abi-scheme-frame-parent-offset)
   (cons 'abi-scheme-frame-return-gc-info-offset abi-scheme-frame-return-gc-info-offset)
   (cons 'abi-ctx-from-start-offset abi-ctx-from-start-offset)
   (cons 'abi-ctx-from-end-offset abi-ctx-from-end-offset)
   (cons 'abi-ctx-to-start-offset abi-ctx-to-start-offset)
   (cons 'abi-ctx-to-end-offset abi-ctx-to-end-offset)
   (cons 'abi-ctx-globals-start-offset abi-ctx-globals-start-offset)
   (cons 'abi-ctx-globals-end-offset abi-ctx-globals-end-offset)
   (cons 'abi-ctx-constants-start-offset abi-ctx-constants-start-offset)
   (cons 'abi-ctx-constants-end-offset abi-ctx-constants-end-offset)
   (cons 'abi-ctx-extra-roots-start-offset abi-ctx-extra-roots-start-offset)
   (cons 'abi-ctx-extra-roots-end-offset abi-ctx-extra-roots-end-offset)
   (cons 'abi-ctx-runtime-roots-start-offset abi-ctx-runtime-roots-start-offset)
   (cons 'abi-ctx-runtime-roots-end-offset abi-ctx-runtime-roots-end-offset)
   (cons 'abi-ctx-symbol-table-offset abi-ctx-symbol-table-offset)
   (cons 'abi-ctx-current-exception-offset abi-ctx-current-exception-offset)
   (cons 'abi-ctx-current-parameters-offset abi-ctx-current-parameters-offset)
   (cons 'abi-ctx-gc-count-offset abi-ctx-gc-count-offset)
   (cons 'abi-ctx-type-desc-table-offset abi-ctx-type-desc-table-offset)
   (cons 'abi-ctx-current-prompt-offset abi-ctx-current-prompt-offset)
   (cons 'abi-ctx-current-winders-offset abi-ctx-current-winders-offset)
   (cons 'abi-ctx-reserved-root-offset abi-ctx-reserved-root-offset)
   (cons 'abi-gc-info-live-mask-ptr-offset abi-gc-info-live-mask-ptr-offset)
   (cons 'abi-gc-info-slot-count-offset abi-gc-info-slot-count-offset)
   (cons 'abi-gc-info-site-kind-offset abi-gc-info-site-kind-offset)
   (cons 'abi-gc-info-resume-pc-offset abi-gc-info-resume-pc-offset)
   (cons 'abi-gc-info-reserved-offset abi-gc-info-reserved-offset)
   (cons 'abi-gc-info-site-kind-prompt-boundary abi-gc-info-site-kind-prompt-boundary)
   (cons 'abi-gc-info-aux-base-offset abi-gc-info-aux-base-offset)
   ;; continuation / stack-snapshot layout
   (cons 'abi-continuation-fixed-bytes abi-continuation-fixed-bytes)
   (cons 'abi-continuation-kind-flags-offset abi-continuation-kind-flags-offset)
   (cons 'abi-continuation-resume-pc-offset abi-continuation-resume-pc-offset)
   (cons 'abi-continuation-resume-gc-info-offset abi-continuation-resume-gc-info-offset)
   (cons 'abi-continuation-top-snapshot-offset abi-continuation-top-snapshot-offset)
   (cons 'abi-continuation-top-sfp-offset abi-continuation-top-sfp-offset)
   (cons 'abi-continuation-fields-offset abi-continuation-fields-offset)
   (cons 'abi-continuation-dynamic-state-offset abi-continuation-dynamic-state-offset)
   (cons 'abi-continuation-prompt-chain-offset abi-continuation-prompt-chain-offset)
   (cons 'abi-continuation-winders-offset abi-continuation-winders-offset)
   (cons 'abi-continuation-boundary-tag-offset abi-continuation-boundary-tag-offset)
   (cons 'abi-continuation-reserved-state-offset abi-continuation-reserved-state-offset)
   (cons 'abi-continuation-capture-bytes abi-continuation-capture-bytes)
   (cons 'abi-continuation-flag-full-boundary abi-continuation-flag-full-boundary)
   (cons 'abi-continuation-flag-delimited-boundary abi-continuation-flag-delimited-boundary)
   (cons 'abi-prompt-size abi-prompt-size)
   (cons 'abi-prompt-tag-offset abi-prompt-tag-offset)
   (cons 'abi-prompt-handler-offset abi-prompt-handler-offset)
   (cons 'abi-prompt-parent-offset abi-prompt-parent-offset)
   (cons 'abi-prompt-outer-k-offset abi-prompt-outer-k-offset)
   (cons 'abi-prompt-entry-winders-offset abi-prompt-entry-winders-offset)
   (cons 'abi-prompt-reserved-value-offset abi-prompt-reserved-value-offset)
   (cons 'abi-prompt-boundary-flags-offset abi-prompt-boundary-flags-offset)
   (cons 'abi-prompt-barrier-frame-bytes abi-prompt-barrier-frame-bytes)
   (cons 'abi-prompt-barrier-prompt-offset abi-prompt-barrier-prompt-offset)
   (cons 'abi-mark-size abi-mark-size)
   (cons 'abi-mark-key-offset abi-mark-key-offset)
   (cons 'abi-mark-val-offset abi-mark-val-offset)
   (cons 'abi-mark-next-offset abi-mark-next-offset)
   (cons 'abi-winder-size abi-winder-size)
   (cons 'abi-winder-before-offset abi-winder-before-offset)
   (cons 'abi-winder-after-offset abi-winder-after-offset)
   (cons 'abi-winder-parent-offset abi-winder-parent-offset)
   (cons 'abi-winder-origin-offset abi-winder-origin-offset)
   (cons 'abi-winder-depth-offset abi-winder-depth-offset)
   (cons 'abi-values-header-bytes abi-values-header-bytes)
   (cons 'abi-values-count-offset abi-values-count-offset)
   (cons 'abi-values-data-offset abi-values-data-offset)
   (cons 'abi-type-code-values (abi-type-code 'values))
   (cons 'abi-type-desc-kind-values abi-type-desc-kind-values)
   (cons 'abi-type-code-prompt (abi-type-code 'prompt))
   (cons 'abi-type-code-winder (abi-type-code 'winder))
   (cons 'abi-type-code-mark (abi-type-code 'mark))
   (cons 'abi-immediate-null abi-immediate-null)
   (cons 'abi-snapshot-link-offset abi-snapshot-link-offset)
   (cons 'abi-snapshot-limit-offset abi-snapshot-limit-offset)
   (cons 'abi-snapshot-used-offset abi-snapshot-used-offset)
   (cons 'abi-snapshot-flags-offset abi-snapshot-flags-offset)
   (cons 'abi-snapshot-ur-ret-addr-offset abi-snapshot-ur-ret-addr-offset)
   (cons 'abi-snapshot-ur-parent-sfp-offset abi-snapshot-ur-parent-sfp-offset)
   (cons 'abi-snapshot-reserved-offset abi-snapshot-reserved-offset)
   (cons 'abi-snapshot-cut-sfp-offset abi-snapshot-cut-sfp-offset)
   (cons 'abi-snapshot-flag-cut abi-snapshot-flag-cut)
   (cons 'abi-snapshot-first-frame-offset abi-snapshot-first-frame-offset)
   (cons 'abi-type-code-continuation (abi-type-code 'continuation))
   (cons 'abi-type-code-stack-snapshot (abi-type-code 'stack-snapshot))
   ;; segment header
   (cons 'abi-segment-link-offset abi-segment-link-offset)
   (cons 'abi-segment-owner-offset abi-segment-owner-offset)
   (cons 'abi-segment-limit-offset abi-segment-limit-offset)
   (cons 'abi-segment-used-offset abi-segment-used-offset)
   (cons 'abi-segment-flags-offset abi-segment-flags-offset)
   (cons 'abi-segment-flag-bottom abi-segment-flag-bottom)
   (cons 'abi-segment-ur-ret-addr-offset abi-segment-ur-ret-addr-offset)
   (cons 'abi-segment-ur-parent-sfp-offset abi-segment-ur-parent-sfp-offset)
   (cons 'abi-segment-reserved-offset abi-segment-reserved-offset)
   (cons 'abi-segment-free-next-offset abi-segment-free-next-offset)
   (cons 'abi-segment-first-frame-offset abi-segment-first-frame-offset)
   (cons 'abi-type-desc-kind-offset abi-type-desc-kind-offset)
   (cons 'abi-type-desc-ptr-off-offset abi-type-desc-ptr-off-offset)
   (cons 'abi-type-desc-n-ptr-offset abi-type-desc-n-ptr-offset)
   (cons 'abi-type-desc-layout-ptr-offset abi-type-desc-layout-ptr-offset)
   (cons 'abi-type-desc-nptr-explicit abi-type-desc-nptr-explicit)
   (cons 'abi-type-desc-ptr-explicit abi-type-desc-ptr-explicit)
   (cons 'abi-type-desc-kind-continuation abi-type-desc-kind-continuation)
   (cons 'abi-type-desc-kind-prompt abi-type-desc-kind-prompt)
   (cons 'abi-type-desc-kind-stack-snapshot abi-type-desc-kind-stack-snapshot)
   (cons 'abi-type-desc-kind-record abi-type-desc-kind-record)
   (cons 'abi-type-desc-kind-winder abi-type-desc-kind-winder)
   (cons 'abi-type-desc-kind-mark abi-type-desc-kind-mark)
   (cons 'abi-object-layout-field-count-offset abi-object-layout-field-count-offset)
   (cons 'abi-object-layout-bitmap-ptr-offset abi-object-layout-bitmap-ptr-offset)
   (cons 'abi-object-payload-offset abi-object-payload-offset)
   (cons 'abi-object-header-size-shift abi-object-header-size-shift)
   (cons 'abi-object-header-type-shift abi-object-header-type-shift)
   (cons 'abi-object-header-type-mask abi-object-header-type-mask)
   (cons 'abi-tag-mask abi-tag-mask)
   (cons 'abi-tag-symbol abi-tag-symbol)
   (cons 'abi-tag-reserved-min abi-tag-reserved-min)
   (cons 'abi-tag-heap-pointer abi-tag-heap-pointer)
   (cons 'abi-object-header-size-mask abi-object-header-size-mask)
   (cons 'abi-exit-type abi-exit-type)
   (cons 'abi-exit-arity abi-exit-arity)
   (cons 'abi-exit-arithmetic-overflow abi-exit-arithmetic-overflow)
   (cons 'abi-exit-alloc-exhausted abi-exit-alloc-exhausted)
   (cons 'abi-exit-heap-corrupt abi-exit-heap-corrupt)
   (cons 'abi-exit-invalid-tag abi-exit-invalid-tag)
   (cons 'abi-exit-no-prompt abi-exit-no-prompt)
   (cons 'abi-exit-result-arity abi-exit-result-arity)
   (cons 'abi-frame-header-bytes abi-frame-header-bytes)
   (cons 'abi-frame-return-offset abi-frame-return-offset)
   (cons 'abi-frame-parent-offset abi-frame-parent-offset)
   (cons 'rv64-boot-trap-address rv64-boot-trap-address)
   (cons 'rv64-boot-trap-magic rv64-boot-trap-magic)))
(for ([p (in-list expected-abi-constants)])
  (check-equal? (hash-ref macro-constants (car p) #f) (cdr p)
                (format "runtime abi macro ~a" (car p))))

(define bundle (load-srt-bundle))
(define helper (srt-bundle-helper bundle))

;; ---------------------------------------------------------------------------
;; rt-compiled runtime bundle + boundary contract

(check-equal? (srt-helper-export-name helper) 'sc_gc_alloc_raw)
(check-true (symbol? (srt-helper-link-label helper)))
(check-true (> (srt-helper-frame-size helper) 0))
(check-equal? (vector-length (srt-helper-param-offsets helper)) 5)
;; scheme 24B header, five raw parameters at scheme frame slot offsets.
(check-equal? (vector-ref (srt-helper-param-offsets helper) 0) 24)
(check-equal? (vector-ref (srt-helper-param-offsets helper) 1) 32)
(check-equal? (vector-ref (srt-helper-param-offsets helper) 2) 40)
(check-equal? (vector-ref (srt-helper-param-offsets helper) 3) 48)
(check-equal? (vector-ref (srt-helper-param-offsets helper) 4) 56)
(check-true (>= (srt-helper-budget helper)
                (srt-helper-frame-size helper)))
(check-equal? (sort (hash-keys (srt-bundle-helpers bundle)) symbol<?)
              '(sc_gc_alloc_raw sc_stack_abort sc_stack_apply
                sc_stack_capture sc_stack_restore))
(define capture-helper (hash-ref (srt-bundle-helpers bundle) 'sc_stack_capture))
(define restore-helper (hash-ref (srt-bundle-helpers bundle) 'sc_stack_restore))
(define abort-helper (hash-ref (srt-bundle-helpers bundle) 'sc_stack_abort))
(define apply-helper (hash-ref (srt-bundle-helpers bundle) 'sc_stack_apply))
(check-equal? (vector-length (srt-helper-param-offsets capture-helper)) 9)
(check-equal? (vector-length (srt-helper-param-offsets restore-helper)) 8)
(check-equal? (vector-length (srt-helper-param-offsets abort-helper)) 6)
(check-equal? (vector-length (srt-helper-param-offsets apply-helper)) 13)

;; All runtime source functions/globals are compiled with the srt frame layout and
;; aliased under their source names for the scheme image.
(define rt-prelayout (srt-bundle-renamed-prelayout bundle))
(check-true (> (length (srt-prelayout-program-defined-labels* rt-prelayout)) 0))

;; ---------------------------------------------------------------------------
;; scheme image links the rt runtime artifact and aliases

(define prog-src
  "(module (app) scheme
     (define (main) (let ((p (cons 1 2))) (+ (car p) (cdr p))))
     (provide main))")
(define mp (expand-program (read-program-string prog-src '<rt-runtime-app>)))
(define scheme-prog (parse-scheme-program (macro-program-modules mp) #f))
(define asm (compile-scheme-program/asm scheme-prog))
(define asm-items (asm:asm-program-program-items asm))
;; Scheme and srt are relaxed together after pcode merge, so small-program
;; cross-artifact branches resolve to exact short/medium forms (no
;; conservative ±2GiB auipc forms).
(check-false
 (for/or ([it (in-list asm-items)])
   (and (pair? it)
        (memq (car it) '(branch-auipc-jalr jump-auipc-jalr))
        #t)))
(define defined (asm:asm-program-defined-labels asm))
(for ([l (in-list '(sc_gc_alloc_raw sc_gc_copy_forward sc_gc_scan_window
                    sc_gc_scan_object sc_gc_scan_range sc_gc_scan_layout
                    sc_gc_scan_continuation sc_gc_scan_snapshot_chain
                    sc_gc_scan_prompt sc_gc_scan_winder sc_gc_scan_mark
                    sc_gc_scan_values
                    sc_stack_capture sc_stack_restore sc_stack_abort
                    sc_stack_apply))])
  (check-true (and (member l defined) #t)))
(define bss (asm:asm-program-bss-labels asm))
(for ([g (in-list '(sc_gc_from_start sc_gc_from_end
                    sc_gc_to_start sc_gc_to_end sc_gc_to_ap))])
  (check-true (and (member (list g) bss) #t)))
(define data (asm:asm-program-data-labels asm))
(check-false (and (member (list 'sc_gc_from_start) data) #t))

;; The helper entry label emitted by rt is present in the merged code.
(check-true (and (member (list (srt-helper-link-label helper)) defined) #t))

;; Full scheme source compile goes through the rt runtime bundle.
(define app-img
  (compile-scheme-source
   "(module (app) scheme
      (define (main) 42)
      (provide main))"))
(check-true (> (bytes-length app-img) 0))

(printf "tests/backend/scheme-srt: ok\n")
