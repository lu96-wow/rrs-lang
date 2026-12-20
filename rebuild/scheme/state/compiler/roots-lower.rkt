#lang racket/base

;; Scheme root-state helpers: control globals, symbol intern table cell label,
;; and global-roots table metadata.
;;
;; Module-init / __scheme-start orchestration remains in the scheme compiler;
;; this module owns the state-side global cell declarations and global root
;; metadata consumed by GC.

(provide scheme-symbol-intern-table-label
         scheme-symbol-intern-table-capacity
         scheme-symbol-intern-table-size
         scheme-control-globals
         scheme-global-root-items)

(require "../../../rt/compiler/core/api.rkt"
         "../../../rt/compiler/core/emit/data.rkt"
         "layout.rkt"
         "lowering-state.rkt")

;; Program-wide hidden symbol intern table (initialized by __scheme-start).
(define scheme-symbol-intern-table-label
  '(%scheme-runtime symbol-intern-table))
(define scheme-symbol-intern-table-capacity 256)
(define scheme-symbol-intern-table-size
  (+ 8 (* 8 scheme-symbol-intern-table-capacity)))

;; Control/runtime global cells shared across modules.  Duplicate labels are
;; deduplicated when module cores are combined.
(define (scheme-control-globals)
  (list (make-core-global scheme-symbol-intern-table-label val-type
                          (core-i scheme-imm-false))
        (make-core-global control-prompt-chain-label val-type
                          (core-i scheme-imm-false))
        (make-core-global control-winders-label val-type
                          (core-i scheme-imm-false))
        (make-core-global control-marks-label val-type
                          (core-i scheme-imm-false))
        (make-core-global control-next-tag-label val-type
                          (core-i (scheme-tag-fixnum 2)))
        (make-core-global control-compose-targets-label val-type
                          (core-i scheme-imm-false))
        ;; Raw (non-GC-root) cell holding the active per-call boundary-state
        ;; pointer for scheme -> rt boundary return recovery.
        (make-core-global scheme-boundary-state-cell-label raw-type
                          (core-i 0))))

;; Global roots table: count followed by one base-relative cell offset per
;; module global.  GC scans each cell as a Scheme `value` slot and writes the
;; relocated pointer back in place.
(define (scheme-global-root-items module)
  ;; Only Scheme value globals are GC roots.  Raw globals (for example the
  ;; scheme boundary-state pointer cell) live in the same data section but are
  ;; explicitly outside the value root table.
  (define globals
    (filter (lambda (g) (eq? (core-global-type g) val-type))
            (core-module-globals module)))
  (append
   (list (list 'align 8)
         (data-label-def 'scheme-global-roots)
         (data-word (length globals)))
   (for/list ([g (in-list globals)])
     (data-rel-ref (core-global-label g) 'scheme-global-roots))))
