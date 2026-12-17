#lang racket/base

;; Scheme lower pass: raw scheme-module -> core-module with scheme functions.
;;
;; Lowering model:
;; - parameters, locals, temporaries and results live in explicit value frame
;;   slots; vregs are short-lived computation temporaries only;
;; - closure capture/box decisions come from closure.rkt;
;; - closures are flat heap objects { header, code-desc, free... }; dynamic
;;   application lowers to `app` with runtime tag/type/arity checks;
;; - captured free values are copied into hidden frame params at call time;
;; - captured+mutated locals are boxed (heap box object);
;; - allocations (closure/box) use the scheme ap/lim bump allocator and are
;;   preceded by a safepoint marker for GC metadata.
;;
;; Pass-local helper modules: `lower/state.rkt` (state, slots, allocation,
;; env), `lower/boundary.rkt` (`%rt-call`), `lower/prim.rkt` (value prims),
;; and `lower/control.rkt` (control-object prims).

(provide lower-scheme-module
         lower-scheme-start-fun)

(require racket/list
         "../../common/api.rkt"
         "../../common/diagnostic.rkt"
         "../../core/api.rkt"
         "datum.rkt"
         "names.rkt"
         "closure.rkt"
         "errors.rkt"
         "objects.rkt"
         "lower/state.rkt"
         "lower/boundary.rkt"
         "lower/prim.rkt")

;; ---------------------------------------------------------------------------
;; expression lowering

(define (lower-args-to-slots! ctx env st args)
  (for/list ([a (in-list args)])
    (define op (lower-expr! ctx env st a))
    (define slot (new-temp-slot! st 'arg))
    (store-slot! st slot op)
    slot))

(define (lower-expr! ctx env st e)
  (cond
    [(s-lit? e) (core-i (literal->tagged (s-lit-datum e) (s-lit-src e)))]
    [(s-local? e)
     (define loc (env-lookup env (s-local-key e)))
     (unless loc
       (scheme-fail 'scheme-lower "unbound local key"
                    (s-local-key e) (s-local-src e)))
     (emit-loc-read! st loc 'local)]
    [(s-global? e)
     (define id (new-vreg! st val-type 'value "global"))
     (emit! st 'global-get #f (core-v id) (core-g (s-global-label e)))
     (core-v id)]
    [(s-prim-ref? e)
     (scheme-fail 'scheme-lower
                  "primitive used as a value is not supported in v1"
                  (s-prim-ref-name e) (s-prim-ref-src e))]
    [(s-if? e) (lower-if! ctx env st e)]
    [(s-begin? e)
     (define exprs (s-begin-exprs e))
     (unless (pair? exprs)
       (scheme-fail 'scheme-lower "empty begin" 'begin (s-begin-src e)))
     (let loop ([es exprs])
       (cond
         [(null? (cdr es)) (lower-expr! ctx env st (car es))]
         [else (void (lower-expr! ctx env st (car es)))
               (loop (cdr es))]))]
    [(s-set-local? e)
     (define loc (env-lookup env (s-set-local-key e)))
     (unless loc
       (scheme-fail 'scheme-lower "set! on unbound local"
                    (s-set-local-key e) (s-set-local-src e)))
     (define rhs (lower-expr! ctx env st (s-set-local-rhs e)))
     (emit-loc-write! st loc rhs)
     (core-i scheme-imm-unspecified)]
    [(s-set-global? e)
     (define rhs (lower-expr! ctx env st (s-set-global-rhs e)))
     (define rhs-slot (new-temp-slot! st 'setv))
     (store-slot! st rhs-slot rhs)
     (emit! st 'global-set #f (core-g (s-set-global-label e)) (core-s rhs-slot))
     (core-i scheme-imm-unspecified)]
    [(s-call? e) (lower-call! ctx env st e)]
    [(s-boundary? e)
     (lower-boundary! ctx env st e
                      (lower-args-to-slots! ctx env st (s-boundary-args e)))]
    [(s-prim? e)
     (lower-prim! ctx env st e
                  (lower-args-to-slots! ctx env st (s-prim-args e)))]
    [(s-lambda? e) (lower-lambda-value! ctx env st e)]
    [(s-app? e) (lower-app! ctx env st e)]
    [else
     (scheme-fail 'scheme-lower "unsupported expression node" e #f)]))

(define (lower-if! ctx env st e)
  (define test-op (lower-expr! ctx env st (s-if-test e)))
  (define test-v (ensure-vreg! st test-op val-type 'value "if-test"))
  (define flag-id (new-vreg! st raw-type 'raw "if-flag"))
  (emit! st 'cmp #f 'ne (core-v flag-id) test-v (core-i scheme-imm-false))
  (define then-label (fresh-block-label! st))
  (define else-label (fresh-block-label! st))
  (define merge-label (fresh-block-label! st))
  (define result-slot (new-temp-slot! st 'if-result))
  (emit-term! st 'brnz #f (core-v flag-id) then-label else-label)
  (start-block! st then-label)
  (define then-op (lower-expr! ctx env st (s-if-then e)))
  (store-slot! st result-slot then-op)
  (emit-term! st 'jump #f merge-label)
  (start-block! st else-label)
  (define else-op (lower-expr! ctx env st (s-if-else e)))
  (store-slot! st result-slot else-op)
  (emit-term! st 'jump #f merge-label)
  (start-block! st merge-label)
  (core-s result-slot))

(define (lower-lambda-value! ctx env st lam)
  (define info (closure-lambda-info ctx lam))
  (unless info
    (scheme-fail 'scheme-lower "lambda missing from closure table"
                 'lambda (s-lambda-src lam)))
  (define lambda-label (lambda-info-label info))
  (define free-keys (lambda-info-free-keys info))
  (define size (+ closure-header-size (* 8 (length free-keys))))
  ;; Closure layout: +0 header, +8 code-desc, +16 free values.
  (define ptr (emit-alloc-object! st size type-closure 1))
  (emit! st 'store #f raw-type ptr (core-i closure-code-desc-off)
         (core-c (scheme-code-desc-label lambda-label)))
  (for ([key (in-list free-keys)] [i (in-naturals)])
    (define loc (env-lookup env key))
    (unless loc
      (scheme-fail 'scheme-lower
                   "closure free variable is not in scope"
                   key (s-lambda-src lam)))
    (emit! st 'store #f val-type ptr
           (core-i (+ closure-free-off (* 8 i)))
           (core-s (loc-slot loc))))
  ptr)

(define (lower-app! ctx env st e)
  (define rator (s-app-rator e))
  (cond
    [(s-lambda? rator)
     ;; Immediate lambda application (let / beta reduction): evaluate operands
     ;; left-to-right into slots, bind formal keys to those slots (boxing
     ;; captured+mutated formals), lower body.
     (define formals (s-lambda-formals rator))
     (define args (s-app-args e))
     (unless (= (length formals) (length args))
       (scheme-fail 'scheme-lower
                    (format "lambda expects ~a arguments, got ~a"
                            (length formals) (length args))
                    'app (s-app-src e)))
     (define arg-slots (lower-args-to-slots! ctx env st args))
     (define bindings
       (for/list ([f (in-list formals)] [slot (in-list arg-slots)])
         (cons (scheme-formal-key f)
               (bind-loc! ctx st (scheme-formal-key f) slot))))
     (lower-expr! ctx (env-extend env bindings) st (s-lambda-body rator))]
    [else
     ;; Dynamic closure call: evaluate rator first and park it in a slot so
     ;; later argument evaluation cannot lose or mutate it; then args; then
     ;; safepoint and `app`.
     (define rator-op (lower-expr! ctx env st rator))
     (define rator-slot (new-temp-slot! st 'rator))
     (store-slot! st rator-slot rator-op)
     (define arg-slots (lower-args-to-slots! ctx env st (s-app-args e)))
     (emit-safepoint! st)
     (define result-slot (new-temp-slot! st 'app-result))
     (define ret-label (fresh-ret! st))
     (apply emit! st 'app #f
            (core-s result-slot) (core-s rator-slot)
            (append (map core-s arg-slots) (list ret-label)))
     (core-s result-slot)]))

(define (lower-call! ctx env st e)
  (define arg-slots (lower-args-to-slots! ctx env st (s-call-args e)))
  (emit-safepoint! st)
  (define ret-label (fresh-ret! st))
  (define result-slot (new-temp-slot! st 'call-result))
  (apply emit! st 'call #f
         (core-s result-slot) (core-c (s-call-label e))
         (append (map core-s arg-slots) (list ret-label)))
  (core-s result-slot))

;; ---------------------------------------------------------------------------
;; function / module lowering

(define (finish-fun! st label name params ret meta src)
  (emit-term! st 'ret #f ret)
  (define blocks (reverse (lstate-blocks-rev st)))
  (make-core-fun label name params val-type
                 (reverse (lstate-vregs-rev st))
                 (reverse (lstate-slots-rev st))
                 'entry blocks src meta))

(define (lower-function ctx fun boundaries)
  (define fun-label (scheme-fun-label fun))
  (define st (make-lstate fun-label boundaries))
  (define formals (scheme-fun-formals fun))
  (define slots
    (for/list ([f (in-list formals)])
      (define slot (new-slot! st 'value (symbol->string (scheme-formal-name f))))
      (cons f slot)))
  (define params
    (for/list ([p (in-list slots)]) (make-core-param (cdr p))))
  (define bindings
    (for/list ([p (in-list slots)])
      (define f (car p))
      (define slot (cdr p))
      (define key (scheme-formal-key f))
      (cons key (bind-loc! ctx st key slot))))
  (define result (lower-expr! ctx bindings st (scheme-fun-body fun)))
  (finish-fun! st fun-label (scheme-fun-name fun) params result
               (make-core-scheme-meta (length params) 0 '())
               (scheme-fun-src fun)))

(define (lower-closure-fun ctx entry boundaries)
  (define lam (lambda-entry-node entry))
  (define info (lambda-entry-info entry))
  (define label (lambda-info-label info))
  (define free-keys (lambda-info-free-keys info))
  (define st (make-lstate label boundaries))
  (define formals (s-lambda-formals lam))
  (define user-slots
    (for/list ([f (in-list formals)])
      (define slot (new-slot! st 'value (symbol->string (scheme-formal-name f))))
      (cons f slot)))
  (define env-slots
    (for/list ([key (in-list free-keys)])
      (define slot (new-slot! st 'value "env"))
      (cons key slot)))
  (define params
    (for/list ([p (in-list (append user-slots env-slots))])
      (make-core-param (cdr p))))
  (define user-bindings
    (for/list ([p (in-list user-slots)])
      (define f (car p))
      (define slot (cdr p))
      (define key (scheme-formal-key f))
      (cons key (bind-loc! ctx st key slot))))
  (define env-bindings
    (for/list ([p (in-list env-slots)])
      (define key (car p))
      (define slot (cdr p))
      ;; Hidden env slots already carry the box pointer for boxed free keys.
      (cons key (if (closure-boxed? ctx key)
                    (list 'box slot)
                    (list 'value slot)))))
  (define bindings (append user-bindings env-bindings))
  (define result (lower-expr! ctx bindings st (s-lambda-body lam)))
  (finish-fun! st label 'lambda params result
               (make-core-scheme-meta (length formals) (length free-keys) '())
               (s-lambda-src lam)))

;; Every module global cell exists in scheme-data before module initialization
;; with the safe immediate `undefined`; actual values are stored by the
;; synthetic module init function in source order.  This keeps every global root
;; valid for the strict GC even if an earlier initializer allocates and triggers
;; GC while later globals are still uninitialized.
(define (lower-global-cell g)
  (make-core-global (scheme-global-label g)
                    val-type
                    (core-i scheme-imm-undefined)))

(define (lower-module-init-fun ctx globals boundaries path)
  (define init-label (scheme-module-init-label path))
  (define st (make-lstate init-label boundaries))
  (for ([g (in-list globals)])
    (define op (lower-expr! ctx '() st (scheme-global-init g)))
    (emit! st 'global-set #f (core-g (scheme-global-label g)) op))
  (finish-fun! st init-label '#%module-init '()
               (core-i scheme-imm-unspecified)
               (make-core-scheme-meta 0 0 '())
               (and (pair? globals) (scheme-global-src (car globals)))))

(define (lower-scheme-module mod #:boundaries [boundaries '()])
  (with-scheme-diagnostics
   (lambda ()
     (define path (scheme-module-path mod))
     (define raw-globals (scheme-module-globals mod))
     (define ctx (analyze-scheme-closures mod))
     (define funs
       (for/list ([f (in-list (scheme-module-funs mod))])
         (lower-function ctx f boundaries)))
     (define closure-funs
       (for/list ([entry (in-list (closure-entries ctx))])
         (lower-closure-fun ctx entry boundaries)))
     (define user-global-cells
       (for/list ([g (in-list raw-globals)])
         (lower-global-cell g)))
     (define init-fun
       (and (pair? raw-globals)
            (lower-module-init-fun ctx raw-globals boundaries path)))
     (define control-globals
       (list (make-core-global control-prompt-chain-label val-type
                               (core-i scheme-imm-false))
             (make-core-global control-winders-label val-type
                               (core-i scheme-imm-false))
             (make-core-global control-marks-label val-type
                               (core-i scheme-imm-false))
             (make-core-global control-next-tag-label val-type
                               (core-i (scheme-tag-fixnum 2)))))
     (values (make-core-module path
                               (append user-global-cells control-globals)
                               (append funs closure-funs
                                       (if init-fun (list init-fun) '())))
             '()))))

;; Compiler-generated scheme entry wrapper: call each module initializer in
;; provider-first order (each call is a safepoint/return point), then tailcall
;; the user entry function.  The top-level fake frame preserves SFP[0]=halt, so
;; the entry result returns directly to the boot halt path.
(define (lower-scheme-start-fun entry-label init-labels
                                #:boundaries [boundaries '()])
  (define st (make-lstate scheme-start-label boundaries))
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
