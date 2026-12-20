#lang racket/base

;; Scheme lower pass trunk: raw scheme-module -> core-module.
;;
;; Pipeline position:
;;   parse -> closure analysis -> module/function lowering -> core IR
;;
;; This file owns the module-level orchestration:
;;   - merge compiler-known runtime boundaries;
;;   - collect/allocate hidden constant globals;
;;   - lower module functions, closure lambdas, user globals, module init;
;;   - emit global cells/control roots;
;;   - synthesize the program entry wrapper (`__scheme-start`).
;;
;; Local lowering lives in sibling modules:
;;   lower/state.rkt    : per-function frame slots/vregs/blocks/env helpers
;;   lower/expr.rkt     : expression dispatch, calls, closures, let/beta
;;   lower/function.rkt : module function, closure, case-clause bodies
;;   lower/constant.rkt : quoted/literal constant collection + materialization
;;   lower/prim.rkt     : small core primitives + apply/app-list
;;   lower/symbol.rkt   : symbol interning + symbol primitives
;;   lower/object.rkt   : pairs/vectors/strings/bytes/records + runtime calls
;;   lower/number.rkt   : fixnum/bignum arithmetic
;;   lower/hash.rkt     : hash table constructors/operations
;;   lower/control.rkt  : prompt/mark/winder/continuation control primitives
;;   lower/boundary.rkt : compiler-managed scheme -> rt calls

(provide lower-scheme-module
         lower-scheme-start-fun
         scheme-module-fun-value-labels)

(require racket/list
         "../../rt/compiler/common/api.rkt"
         "../../rt/compiler/common/diagnostic.rkt"
         "../../rt/compiler/core/api.rkt"
         "datum.rkt"
         "names.rkt"
         "closure.rkt"
         "errors.rkt"
         "objects.rkt"
         "meta.rkt"
         "lower/state.rkt"
         "lower/expr.rkt"
         "lower/function.rkt"
         "lower/object.rkt"
         "lower/constant.rkt")

;; ---------------------------------------------------------------------------
;; module globals and initializer

;; Every module global cell exists in scheme-data before module initialization
;; with the safe immediate `undefined`; actual values are stored by the
;; synthetic module init function in source order.  This keeps every global root
;; valid for the strict GC even if an earlier initializer allocates and triggers
;; GC while later globals are still uninitialized.
(define (lower-global-cell g)
  (make-core-global (scheme-global-label g)
                    val-type
                    (core-i scheme-imm-undefined)))

(define (lower-constant-cell label)
  (make-core-global label val-type (core-i scheme-imm-undefined)))

;; Control/runtime globals shared across programs.  Duplicate labels are
;; deduplicated when module cores are combined.
(define (lower-control-globals)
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

(define (emit-fun-value-closure! st fun-label)
  ;; Module functions have no free environment slots, so the cached
  ;; first-class procedure object is a 16-byte closure header+codesc.
  (define ptr (emit-alloc-object! st closure-header-size type-closure 1))
  (emit! st 'store #f raw-type ptr (core-i closure-code-desc-off)
         (core-c (scheme-code-desc-label fun-label)))
  ptr)

(define (lower-module-init-fun ctx globals const-entries const-labels
                               fun-value-labels boundaries path)
  (define init-label (scheme-module-init-label path))
  (define st (make-lstate init-label boundaries const-labels))
  ;; Quoted/literal constants are initialized before user globals in
  ;; deterministic first-occurrence order.  Symbols canonicalize through the
  ;; program-wide intern table; compound objects keep their own identity.
  (for ([ent (in-list const-entries)])
    (define label (car ent))
    (define desc (cadr ent))
    (define op (lower-constant-value! st desc (caddr ent)))
    (emit! st 'global-set #f (core-g label) op))
  ;; Cached first-class closures for module functions referenced as values.
  ;; They must be ready before user global initializers can read them.
  (for ([fun-label (in-list fun-value-labels)])
    (define op (emit-fun-value-closure! st fun-label))
    (emit! st 'global-set #f
           (core-g (scheme-fun-value-label fun-label)) op))
  (for ([g (in-list globals)])
    (define op (lower-expr! ctx '() st (scheme-global-init g)))
    (emit! st 'global-set #f (core-g (scheme-global-label g)) op))
  (finish-core-fun! st init-label '#%module-init '()
                    (core-i scheme-imm-unspecified)
                    (make-core-scheme-meta 0 0 '())
                    (and (pair? globals) (scheme-global-src (car globals)))))

;; ---------------------------------------------------------------------------
;; module lowering

(define (scheme-module-fun-value-labels mod)
  (collect-fun-ref-labels mod))

(define (lower-scheme-module mod
                             #:boundaries [boundaries '()]
                             #:fun-value-labels [fun-value-label-set #f])
  (with-scheme-diagnostics
   (lambda ()
     (define path (scheme-module-path mod))
     (define boundaries* boundaries)
     (define raw-globals (scheme-module-globals mod))
     (define-values (const-entries const-labels)
       (collect-constants mod path))

     ;; Closure capture/mutation decisions are computed once for the module.
     (define ctx (analyze-scheme-closures mod))

     ;; Which module-local functions are ever referenced as first-class
     ;; values?  The program pass supplies the program-wide referenced set so a
     ;; provider also materializes functions only used as values by importers.
     ;; Standalone module compilation falls back to this module's own refs.
     (define needed-set
       (cond
         [(hash? fun-value-label-set) fun-value-label-set]
         [(list? fun-value-label-set)
          (for/hash ([l (in-list fun-value-label-set)]) (values l #t))]
         [else
          (for/hash ([l (in-list (collect-fun-ref-labels mod))])
            (values l #t))]))
     (define referenced-own-funs
       (filter (lambda (f)
                 (hash-has-key? needed-set (scheme-fun-label f)))
               (scheme-module-funs mod)))
     (define fun-value-labels
       (map scheme-fun-label referenced-own-funs))

     (define const-cells
       (for/list ([ent (in-list const-entries)])
         (lower-constant-cell (car ent))))
     (define fun-value-cells
       (for/list ([fun-label (in-list fun-value-labels)])
         (lower-constant-cell (scheme-fun-value-label fun-label))))
     (define user-global-cells
       (for/list ([g (in-list raw-globals)])
         (lower-global-cell g)))
     (define funs
       (for/list ([f (in-list (scheme-module-funs mod))])
         (lower-function ctx f boundaries* const-labels)))
     (define closure-funs
       (for/list ([entry (in-list (closure-entries ctx))])
         (lower-closure-fun ctx entry boundaries* const-labels)))
     (define case-clause-funs
       (append*
        (for/list ([entry (in-list (closure-case-entries ctx))])
          (lower-case-lambda-funs ctx entry boundaries* const-labels))))
     (define init-fun
       (and (or (pair? raw-globals)
                (pair? const-entries)
                (pair? fun-value-labels))
            (lower-module-init-fun ctx raw-globals
                                   const-entries const-labels
                                   fun-value-labels
                                   boundaries* path)))

     (values
      (make-core-module
       path
       (append const-cells fun-value-cells user-global-cells
               (lower-control-globals))
       (append funs closure-funs case-clause-funs
               (if init-fun (list init-fun) '())))
      '()))))

;; ---------------------------------------------------------------------------
;; program entry wrapper

;; Compiler-generated scheme entry wrapper: initialize the program-wide symbol
;; intern table, call each module initializer in provider-first order (each
;; call is a safepoint/return point), then tailcall the user entry function.
;; The top-level fake frame preserves SFP[0]=halt, so the entry result returns
;; directly to the boot halt path.
(define (lower-scheme-start-fun entry-label init-labels
                                #:boundaries [boundaries '()])
  (define st (make-lstate scheme-start-label boundaries))
  ;; The symbol intern table must exist and be rooted before any module
  ;; initializer can construct quoted symbols or call string->symbol.
  (define table-slot
    (emit-alloc-object! st scheme-symbol-intern-table-size type-vector 0))
  (rt-call! st 'scheme.objects/vector-init 'void
            (list table-slot
                  (core-i (scheme-tag-fixnum
                           scheme-symbol-intern-table-capacity))
                  (core-i scheme-imm-false))
            '(raw fixnum raw))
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
