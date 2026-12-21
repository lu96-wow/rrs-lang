#lang racket/base

;; Local expression lowering: raw scheme expression AST -> core IR instructions.
;;
;; Everything here is function-local: argument home-slot selection, control
;; flow, closure construction, calls, and primitive dispatch.  Module/function
;; orchestration stays in `../lower.rkt`.

(provide lower-expr!
         lower-args-to-slots!)

(require racket/list
         "../../../rt/compiler/core/api.rkt"
         "../datum.rkt"
         "../names.rkt"
         "../closure.rkt"
         "../objects.rkt"
         "../meta.rkt"
         "../errors.rkt"
         "state.rkt"
         "boundary.rkt"
         "object.rkt"
         "constant.rkt"
         "number.rkt"
         "prim.rkt"
         "control.rkt")

;; ---------------------------------------------------------------------------
;; argument home slots

(define (simple-local-arg? e env)
  (and (s-local? e)
       (let ([loc (env-lookup env (s-local-key e))])
         (and loc (eq? (loc-kind loc) 'value)))))

(define (simple-immediate-lit? e)
  (and (s-lit? e)
       (let ([d (s-lit-datum e)])
         (or (boolean? d)
             (null? d)
             (and (exact-integer? d) (fixnum? d))))))

(define (lower-args-to-slots! ctx env st args)
  ;; If every operand is side-effect-free (a value local or immediate literal),
  ;; existing local slots can be used directly as argument home slots without
  ;; copying.  This keeps hot arithmetic recursion frames small.
  (define simple-all?
    (andmap (lambda (a)
              (or (simple-local-arg? a env)
                  (simple-immediate-lit? a)))
            args))
  (for/list ([a (in-list args)])
    (cond
      [(and simple-all? (simple-local-arg? a env))
       (loc-slot (env-lookup env (s-local-key a)))]
      [else
       (define before (lstate-next-slot st))
       (define op (lower-expr! ctx env st a))
       ;; If lowering the argument produced a fresh temporary slot (for example
       ;; a subexpression result), reuse it directly as the argument home slot
       ;; instead of copying into another short-lived slot.
       (cond
         [(and (core-operand-slot? op)
               (>= (core-operand-slot-id op) before))
          (core-operand-slot-id op)]
         [else
          (define slot (new-temp-slot! st 'arg))
          (store-slot! st slot op)
          slot])])))

;; ---------------------------------------------------------------------------
;; expression dispatch

(define (finish-expr! st op tail?)
  (cond
    [tail?
     (emit-term! st 'ret #f op)
     terminated]
    [else op]))

(define (lower-expr! ctx env st e #:tail? [tail? #f])
  (define (deliver op) (finish-expr! st op tail?))
  (cond
    [(s-lit? e)
     (define d (s-lit-datum e))
     (deliver
      (if (and (exact-integer? d) (not (fixnum? d)))
          (lower-integer-literal! st d (s-lit-src e))
          (core-i (literal->tagged d (s-lit-src e)))))]
    [(s-const? e) (deliver (lower-constant-ref! st e))]
    [(s-local? e)
     (define loc (env-lookup env (s-local-key e)))
     (unless loc
       (scheme-fail 'scheme-lower "unbound local key"
                    (s-local-key e) (s-local-src e)))
     (deliver (emit-loc-read! st loc 'local))]
    [(s-global? e)
     (define id (new-vreg! st val-type 'value "global"))
     (emit! st 'global-get #f (core-v id) (core-g (s-global-label e)))
     (deliver (core-v id))]
    [(s-fun-ref? e)
     (deliver
      (emit-global-load! st
                         (scheme-fun-value-label (s-fun-ref-label e))
                         "fun-value"))]
    [(s-prim-ref? e)
     (deliver (emit-global-load! st (s-prim-ref-label e) "prim-value"))]
    [(s-if? e) (lower-if! ctx env st e #:tail? tail?)]
    [(s-begin? e)
     (define exprs (s-begin-exprs e))
     (unless (pair? exprs)
       (scheme-fail 'scheme-lower "empty begin" 'begin (s-begin-src e)))
     (cond
       [tail?
        (let loop ([es exprs])
          (cond
            [(null? (cdr es))
             (lower-expr! ctx env st (car es) #:tail? #t)]
            [else
             (void (lower-expr! ctx env st (car es)))
             (loop (cdr es))]))]
       [else
        (let loop ([es exprs])
          (cond
            [(null? (cdr es)) (lower-expr! ctx env st (car es))]
            [else (void (lower-expr! ctx env st (car es)))
                  (loop (cdr es))]))])]
    [(s-set-local? e)
     (define loc (env-lookup env (s-set-local-key e)))
     (unless loc
       (scheme-fail 'scheme-lower "set! on unbound local"
                    (s-set-local-key e) (s-set-local-src e)))
     (define rhs (lower-expr! ctx env st (s-set-local-rhs e)))
     (emit-loc-write! st loc rhs)
     (deliver (core-i scheme-imm-unspecified))]
    [(s-set-global? e)
     (define rhs (lower-expr! ctx env st (s-set-global-rhs e)))
     (define rhs-slot (new-temp-slot! st 'setv))
     (store-slot! st rhs-slot rhs)
     (emit! st 'global-set #f (core-g (s-set-global-label e)) (core-s rhs-slot))
     (deliver (core-i scheme-imm-unspecified))]
    [(s-call? e) (lower-call! ctx env st e #:tail? tail?)]
    [(s-boundary? e)
     (deliver
      (lower-boundary! ctx env st e
                       (lower-args-to-slots! ctx env st (s-boundary-args e))))]
    [(s-prim? e)
     (define pop (lower-prim! ctx env st e
                              (lower-args-to-slots! ctx env st (s-prim-args e))
                              #:tail? tail?))
     (if (eq? pop terminated)
         terminated
         (deliver pop))]
    [(s-record-new? e)
     (define field-slots
       (lower-args-to-slots! ctx env st (s-record-new-fields e)))
     (deliver (lower-record-new-slots! st (s-record-new-type-code e)
                                       field-slots (s-record-new-src e)))]
    [(s-record-pred? e)
     (define arg-slot
       (car (lower-args-to-slots! ctx env st (list (s-record-pred-arg e)))))
     (deliver (lower-record-pred-slot! st (s-record-pred-type-code e) arg-slot))]
    [(s-record-ref? e)
     (define arg-slot
       (car (lower-args-to-slots! ctx env st (list (s-record-ref-arg e)))))
     (deliver (lower-record-ref-slot! st (s-record-ref-type-code e)
                                      (s-record-ref-index e) arg-slot))]
    [(s-lambda? e) (deliver (lower-lambda-value! ctx env st e))]
    [(s-case-lambda? e) (deliver (lower-case-lambda-value! ctx env st e))]
    [(s-app? e) (lower-app! ctx env st e #:tail? tail?)]
    [else
     (scheme-fail 'scheme-lower "unsupported expression node" e #f)]))

;; ---------------------------------------------------------------------------
;; control flow / closures / calls

(define (lower-if! ctx env st e #:tail? [tail? #f])
  (define test-op (lower-expr! ctx env st (s-if-test e)))
  (define test-v (ensure-vreg! st test-op val-type 'value "if-test"))
  (define flag-id (new-vreg! st raw-type 'raw "if-flag"))
  (emit! st 'cmp #f 'ne (core-v flag-id) test-v (core-i scheme-imm-false))
  (define then-label (fresh-block-label! st))
  (define else-label (fresh-block-label! st))
  (emit-term! st 'brnz #f (core-v flag-id) then-label else-label)
  (cond
    [tail?
     (start-block! st then-label)
     (define then-r (lower-expr! ctx env st (s-if-then e) #:tail? #t))
     (unless (eq? then-r terminated)
       (emit-term! st 'ret #f then-r))
     (start-block! st else-label)
     (define else-r (lower-expr! ctx env st (s-if-else e) #:tail? #t))
     (unless (eq? else-r terminated)
       (emit-term! st 'ret #f else-r))
     terminated]
    [else
     (define merge-label (fresh-block-label! st))
     (define result-slot (new-temp-slot! st 'if-result))
     (start-block! st then-label)
     (define then-op (lower-expr! ctx env st (s-if-then e)))
     (store-slot! st result-slot then-op)
     (emit-term! st 'jump #f merge-label)
     (start-block! st else-label)
     (define else-op (lower-expr! ctx env st (s-if-else e)))
     (store-slot! st result-slot else-op)
     (emit-term! st 'jump #f merge-label)
     (start-block! st merge-label)
     (core-s result-slot)]))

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

(define (lower-case-lambda-value! ctx env st e)
  (define info (closure-case-lambda-info ctx e))
  (unless info
    (scheme-fail 'scheme-lower "case-lambda missing from closure table"
                 'case-lambda (s-case-lambda-src e)))
  (define case-label (case-lambda-info-label info))
  (define free-keys (case-lambda-info-free-keys info))
  (define size (+ closure-header-size (* 8 (length free-keys))))
  ;; Case closure layout is the ordinary closure layout: header, descriptor
  ;; pointer, free values.  Type 18 distinguishes the case-desc from a normal
  ;; code-desc in emit-app.
  (define ptr (emit-alloc-object! st size type-case-closure 1))
  (emit! st 'store #f raw-type ptr (core-i closure-code-desc-off)
         (core-c (if (null? (case-lambda-info-clauses info))
                     scheme-empty-case-desc-label
                     (scheme-case-desc-label case-label))))
  (for ([key (in-list free-keys)] [i (in-naturals)])
    (define loc (env-lookup env key))
    (unless loc
      (scheme-fail 'scheme-lower
                   "case-lambda free variable is not in scope"
                   key (s-case-lambda-src e)))
    (emit! st 'store #f val-type ptr
           (core-i (+ closure-free-off (* 8 i)))
           (core-s (loc-slot loc))))
  ptr)

(define (lower-app! ctx env st e #:tail? [tail? #f])
  (define rator (s-app-rator e))
  (cond
    [(and (s-lambda? rator) (not (s-lambda-rest-formal rator)))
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
       (for/list ([f (in-list formals)]
                  [arg (in-list args)]
                  [slot (in-list arg-slots)])
         (define fkey (scheme-formal-key f))
         ;; A formal may reuse a simple-local argument slot only when neither
         ;; the outer variable nor the formal can be mutated/boxed (and thus
         ;; alias each other).  Otherwise copy the argument into a fresh slot.
         (define needs-copy?
           (and (s-local? arg)
                (or (closure-boxed? ctx fkey)
                    (closure-mutated? ctx fkey)
                    (closure-mutated? ctx (s-local-key arg)))))
         (define bound-slot
           (if needs-copy?
               (let ([fresh (new-temp-slot! st 'let-arg)])
                 (store-slot! st fresh (core-s slot))
                 fresh)
               slot))
         (cons fkey (bind-loc! ctx st fkey bound-slot))))
     (lower-expr! ctx (env-extend env bindings) st (s-lambda-body rator) #:tail? tail?)]
    [else
     ;; Dynamic call: evaluate rator first and park it in a slot so later
     ;; argument evaluation cannot lose or mutate it; then args; then a
     ;; safepoint.  A continuation object (type 9) in rator position enters
     ;; the continuation-apply dispatch; ordinary closures use `app` (or
     ;; `tailcall-app` in tail position).
     (define rator-op (lower-expr! ctx env st rator))
     (define rator-slot (new-temp-slot! st 'rator))
     (store-slot! st rator-slot rator-op)
     (define arg-slots (lower-args-to-slots! ctx env st (s-app-args e)))
     (ensure-alloc-boundary-state-slot! st)
     (emit-safepoint! st)
     (define result-slot (new-temp-slot! st 'app-result))
     (define merge-label (fresh-block-label! st))
     (define cont-resume-block (fresh-block-label! st))
     (define normal-label (fresh-block-label! st))
     (define cont-label (fresh-block-label! st))
     (define check-label (fresh-block-label! st))
     ;; rator pointer tag must be 000 and header type field must be 9.
     (define rv (load-slot! st rator-slot val-type 'value "app-rator"))
     (define low-tag (new-vreg! st raw-type 'raw "app-rator-tag"))
     (emit! st 'binop #f 'and (core-v low-tag) rv (core-i scheme-tag-mask))
     (define tag-ok (new-vreg! st raw-type 'raw "app-rator-tag-ok"))
     (emit! st 'cmp #f 'eq (core-v tag-ok) (core-v low-tag) (core-i 0))
     ;; Only dereference the object header when the low pointer tag is 000;
     ;; immediates go straight to the ordinary app trap path.
     (emit-term! st 'brnz #f (core-v tag-ok)
                 check-label normal-label)
     (start-block! st check-label)
     (define rv2 (load-slot! st rator-slot val-type 'value "app-rator"))
     (define hdr (new-vreg! st raw-type 'raw "app-rator-hdr"))
     (emit! st 'load #f raw-type (core-v hdr) rv2 (core-i 0))
     (define tyraw (new-vreg! st raw-type 'raw "app-rator-tyraw"))
     (emit! st 'binop #f 'shr (core-v tyraw) (core-v hdr) (core-i object-type-shift))
     (define ty (new-vreg! st raw-type 'raw "app-rator-type"))
     (emit! st 'binop #f 'and (core-v ty) (core-v tyraw)
            (core-i object-type-mask))
     (define type-ok (new-vreg! st raw-type 'raw "app-rator-type-ok"))
     (emit! st 'cmp #f 'eq (core-v type-ok) (core-v ty)
            (core-i type-continuation))
     (emit-term! st 'brnz #f (core-v type-ok) cont-label normal-label)

     (start-block! st normal-label)
     (cond
       [tail?
        (define fallback-label (fresh-ret! st))
        (apply emit-term! st 'tailcall-app #f
               (core-s rator-slot)
               (append (map core-s arg-slots) (list fallback-label)))
        (start-block! st cont-label)
        (cond
          [(> (length arg-slots) 1)
           ;; v1 continuations accept only zero or one argument.
           (emit-term! st 'trap #f)]
          [else
           (lower-continuation-dispatch! st rator-slot arg-slots result-slot
                                         cont-resume-block merge-label
                                         (s-app-src e))
           ;; continuation dispatch restores at merge-label; return its result.
           (emit-term! st 'ret #f (core-s result-slot))])
        terminated]
       [else
        (define ret-label (fresh-ret! st))
        (apply emit! st 'app #f
               (core-s result-slot) (core-s rator-slot)
               (append (map core-s arg-slots) (list ret-label)))
        (emit-term! st 'jump #f merge-label)
        (start-block! st cont-label)
        (lower-continuation-dispatch! st rator-slot arg-slots result-slot
                                      cont-resume-block merge-label
                                      (s-app-src e))
        (core-s result-slot)])]))
(define (lower-call! ctx env st e #:tail? [tail? #f])
  (define arg-slots (lower-args-to-slots! ctx env st (s-call-args e)))
  (cond
    [tail?
     (apply emit-term! st 'tailcall #f
            (core-c (s-call-label e))
            (map core-s arg-slots))
     terminated]
    [else
     (emit-safepoint! st)
     (define ret-label (fresh-ret! st))
     (define result-slot (new-temp-slot! st 'call-result))
     (apply emit! st 'call #f
            (core-s result-slot) (core-c (s-call-label e))
            (append (map core-s arg-slots) (list ret-label)))
     (core-s result-slot)]))
