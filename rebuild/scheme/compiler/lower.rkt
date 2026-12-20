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
         (only-in "../state/compiler/roots-lower.rkt"
                  scheme-control-globals
                  [lower-module-init-fun roots-lower-module-init-fun]
                  [lower-scheme-start-fun roots-lower-scheme-start-fun])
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
(define (lower-global-cell label)
  (make-core-global label val-type (core-i scheme-imm-undefined)))

(define (lower-constant-cell label)
  (make-core-global label val-type (core-i scheme-imm-undefined)))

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
     (define fun-value-entries
       (for/list ([fun-label (in-list fun-value-labels)])
         (list (scheme-fun-value-label fun-label) fun-label)))
     (define fun-value-cells
       (for/list ([ent (in-list fun-value-entries)])
         (lower-constant-cell (car ent))))
     (define user-global-cells
       (for/list ([g (in-list raw-globals)])
         (lower-global-cell (scheme-global-label g))))
     (define global-entries
       (for/list ([g (in-list raw-globals)])
         (list (scheme-global-label g)
               (scheme-global-init g)
               (scheme-global-src g))))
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
       (roots-lower-module-init-fun
        path boundaries* const-labels
        const-entries fun-value-entries global-entries
        #:lower-constant lower-constant-value!
        #:lower-global-init (lambda (st init-expr)
                              (lower-expr! ctx '() st init-expr))))

     (values
      (make-core-module
       path
       (append const-cells fun-value-cells user-global-cells
               (scheme-control-globals))
       (append funs closure-funs case-clause-funs
               (if init-fun (list init-fun) '())))
      '()))))

;; ---------------------------------------------------------------------------
;; program entry wrapper
;;
;; Orchestration lives in state/compiler/roots-lower.rkt.  This facade keeps
;; the compiler-side runtime helper call for symbol-intern table initialization
;; (roots-lower has no dependency on scheme/compiler helper manifests).

(define (lower-scheme-start-fun entry-label init-labels
                                #:boundaries [boundaries '()])
  (roots-lower-scheme-start-fun
   entry-label init-labels
   #:boundaries boundaries
   #:emit-table-init
   (lambda (st table-slot)
     (rt-call! st 'scheme.objects/vector-init 'void
               (list table-slot
                     (core-i (scheme-tag-fixnum
                              scheme-symbol-intern-table-capacity))
                     (core-i scheme-imm-false))
               '(raw fixnum raw)))))
