#lang racket/base

;; Scheme root-state helpers: control globals, symbol intern table cell label,
;; global-roots table metadata, and module-init / __scheme-start lowering
;; orchestration.
;;
;; Expression/constant lowering is supplied by the scheme compiler as explicit
;; callbacks so this state module stays free of a reverse scheme/compiler
;; dependency.  Ordering, global sets, cached function closures, table setup,
;; module-init calls and the final entry tailcall are owned here.

(provide scheme-symbol-intern-table-label
         scheme-symbol-intern-table-capacity
         scheme-symbol-intern-table-size
         scheme-module-init-label
         scheme-start-label
         scheme-control-globals
         scheme-global-root-items
         lower-module-init-fun
         lower-scheme-start-fun)

(require racket/list
         "../../../rt/compiler/common/api.rkt"
         "../../../rt/compiler/core/api.rkt"
         "../../../rt/compiler/core/emit/data.rkt"
         "layout.rkt"
         "lowering-state.rkt"
         "meta.rkt")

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
                          (core-i scheme-imm-false))))

;; Global roots table: count followed by one base-relative cell offset per
;; module global.  GC scans each cell as a Scheme `value` slot and writes the
;; relocated pointer back in place.
(define (scheme-global-root-items module)
  ;; Only Scheme value globals are GC roots.  Raw globals (for example any
  ;; boundary-state pointer storage) live outside the value root table;
  ;; boundary-state itself lives in the scheme stack frame and its current
  ;; address is tracked in per-process world-context.wc-boundary-state.
  (define globals
    (filter (lambda (g) (eq? (core-global-type g) val-type))
            (core-module-globals module)))
  (append
   (list (list 'align 8)
         (data-label-def 'scheme-global-roots)
         (data-word (length globals)))
   (for/list ([g (in-list globals)])
     (data-rel-ref (core-global-label g) 'scheme-global-roots))))

;; Per-module synthetic initializer function label (source-order globals).
(define (scheme-module-init-label path)
  (append (module-path-list path) (list '#%module-init)))

;; Compiler-generated scheme entry wrapper label; calls module initializers in
;; provider-first order then tailcalls the user entry function.
(define scheme-start-label '__scheme-start)

;; Cached first-class procedure object for a module function with no free env.
(define (emit-fun-value-closure! st fun-label)
  (define ptr (emit-alloc-object! st closure-header-size type-closure 1))
  (emit! st 'store #f raw-type ptr (core-i closure-code-desc-off)
         (core-c (scheme-code-desc-label fun-label)))
  ptr)

;; Build (<module-path> #%module-init) when the module has any constants,
;; cached function closures, or user globals.  Descriptor shapes:
;;   const-entries      : ((const-label descriptor src) ...)
;;   fun-value-entries  : ((value-global-label fun-label) ...)
;;   global-entries     : ((global-label init-expr src) ...)
;; `#:lower-constant` and `#:lower-global-init` are supplied by the scheme
;; compiler and operate on the roots-owned lowering state.
(define (lower-module-init-fun path boundaries const-labels
                               const-entries fun-value-entries global-entries
                               #:lower-constant lower-constant
                               #:lower-global-init lower-global-init)
  (if (and (null? const-entries)
           (null? fun-value-entries)
           (null? global-entries))
      #f
      (let ([init-label (scheme-module-init-label path)]
            [st (make-lstate (scheme-module-init-label path)
                             boundaries const-labels)])
        ;; Quoted/literal constants are initialized before user globals in
        ;; deterministic first-occurrence order.
        (for ([ent (in-list const-entries)])
          (define label (car ent))
          (define desc (cadr ent))
          (define op (lower-constant st desc (caddr ent)))
          (emit! st 'global-set #f (core-g label) op))
        ;; Cached first-class closures for module functions referenced as
        ;; values must be ready before user global initializers can read them.
        (for ([ent (in-list fun-value-entries)])
          (define value-label (car ent))
          (define fun-label (cadr ent))
          (define op (emit-fun-value-closure! st fun-label))
          (emit! st 'global-set #f (core-g value-label) op))
        (for ([ent (in-list global-entries)])
          (define label (car ent))
          (define init-expr (cadr ent))
          (define op (lower-global-init st init-expr))
          (emit! st 'global-set #f (core-g label) op))
        (finish-core-fun! st init-label '#%module-init '()
                          (core-i scheme-imm-unspecified)
                          (make-core-scheme-meta 0 0 '())
                          (and (pair? global-entries)
                               (caddr (car global-entries)))))))

;; Build the 0-argument __scheme-start wrapper: allocate/initialize the
;; program-wide symbol intern table, call each module init in provider-first
;; order (safepoint before each call), then tailcall the user entry function.
;; `#:emit-table-init` is the compiler-supplied call to the runtime
;; vector-init helper (kept as a callback so state/compiler does not require
;; the scheme compiler's general runtime-helper manifest).
(define (lower-scheme-start-fun entry-label init-labels
                                #:boundaries [boundaries '()]
                                #:emit-table-init emit-table-init)
  (define st (make-lstate scheme-start-label boundaries))
  (define table-slot
    (emit-alloc-object! st scheme-symbol-intern-table-size type-vector 0))
  (emit-table-init st table-slot)
  (emit! st 'global-set #f
         (core-g scheme-symbol-intern-table-label) table-slot)
  (for ([init-label (in-list init-labels)])
    (emit-safepoint! st)
    (define ret-label (fresh-ret! st))
    (emit! st 'call #f #f (core-c init-label) ret-label))
  (emit-term! st 'tailcall #f (core-c entry-label))
  (make-core-fun scheme-start-label 'scheme-start '() val-type
                 (reverse (lstate-vregs-rev st))
                 (reverse (lstate-slots-rev st))
                 'entry
                 (reverse (lstate-blocks-rev st))
                 #f
                 (make-core-scheme-meta 0 0 '())))
