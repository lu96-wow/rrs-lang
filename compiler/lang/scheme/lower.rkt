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
;; - captured+mutated locals are boxed (heap box object, type 8);
;; - allocations (closure/box) use the scheme ap/lim bump allocator and are
;;   preceded by a safepoint marker for GC metadata.

(provide lower-scheme-module)

(require racket/list
         "../../common/api.rkt"
         "../../common/diagnostic.rkt"
         "../../core/api.rkt"
         "datum.rkt"
         "names.rkt"
         "closure.rkt"
         "errors.rkt")

(define val-type 'val)
(define raw-type '(bnum 64 #t))

;; allocation type codes (history-log/stable/05-objects.md)
(define type-closure 7)
(define type-box 8)
(define type-prompt 9)
(define type-continuation 10)
(define type-winder 11)
(define type-mark 12)

;; Internal control-state globals are ordinary module value globals so the
;; existing global-roots table scans/updates them without a separate root list.
(define control-prompt-chain-label '(%scheme-control prompt-chain))
(define control-winders-label '(%scheme-control winders))
(define control-marks-label '(%scheme-control marks))
(define control-next-tag-label '(%scheme-control next-prompt-tag))

(struct lstate
  (fun-label next-vreg next-slot next-block next-point next-ret
   vregs-rev slots-rev blocks-rev current-label current-instrs-rev)
  #:mutable #:transparent)

(define (make-lstate fun-label)
  (lstate fun-label 0 0 1 0 0 '() '() '() 'entry '()))

;; ---------------------------------------------------------------------------
;; emission helpers

(define (new-vreg! st type kind name)
  (define id (lstate-next-vreg st))
  (set-lstate-next-vreg! st (add1 id))
  (set-lstate-vregs-rev!
   st (cons (make-core-vreg id type kind name #f) (lstate-vregs-rev st)))
  id)

(define (new-slot! st kind name)
  (define id (lstate-next-slot st))
  (set-lstate-next-slot! st (add1 id))
  (set-lstate-slots-rev!
   st (cons (make-core-slot id val-type kind name) (lstate-slots-rev st)))
  id)

(define (fresh-block-label! st)
  (define id (lstate-next-block st))
  (set-lstate-next-block! st (add1 id))
  (list 'block id))

(define (fresh-point! st)
  (define id (lstate-next-point st))
  (set-lstate-next-point! st (add1 id))
  (list 'sp id))

(define (fresh-ret! st)
  (define id (lstate-next-ret st))
  (set-lstate-next-ret! st (add1 id))
  (list 'ret id))

(define (start-block! st label)
  (set-lstate-current-label! st label)
  (set-lstate-current-instrs-rev! st '()))

(define (ensure-block! st)
  (unless (lstate-current-label st)
    (start-block! st (fresh-block-label! st)))
  (lstate-current-label st))

(define (emit! st op src . args)
  (ensure-block! st)
  (set-lstate-current-instrs-rev!
   st (cons (apply core-instr op src args) (lstate-current-instrs-rev st))))

(define (emit-term! st op src . args)
  (ensure-block! st)
  (define label (lstate-current-label st))
  (define instrs (reverse (lstate-current-instrs-rev st)))
  (define term (apply core-instr op src args))
  (set-lstate-blocks-rev!
   st (cons (make-core-block label instrs term #f) (lstate-blocks-rev st)))
  (set-lstate-current-label! st #f)
  (set-lstate-current-instrs-rev! st '()))

(define (new-temp-slot! st name)
  (new-slot! st 'value name))

(define (emit-safepoint! st)
  (emit! st 'safepoint #f (fresh-point! st)))

;; Object header word: [63:40]=size [39:16]=type [15:8]=gc [7:3]=flags [2:0]=0
(define (object-header-word size type flags)
  (bitwise-ior (arithmetic-shift size 40)
               (arithmetic-shift type 16)
               (arithmetic-shift flags 3)))

(define (emit-alloc! st size)
  ;; Returns a value-vreg containing the raw heap pointer (low tag 000).
  (define id (new-vreg! st val-type 'value "alloc"))
  (emit! st 'alloc #f (core-v id) (core-i size) (core-i 0) (core-i 0))
  (core-v id))

;; Emit safepoint + bump allocation + object header store.  Returns the pointer
;; value-vreg.  Callers fill any payload fields at offsets >= 8.
(define (emit-alloc-object! st size type flags)
  (emit-safepoint! st)
  (define ptr (emit-alloc! st size))
  (emit! st 'store #f raw-type ptr (core-i 0)
         (core-i (object-header-word size type flags)))
  ptr)

(define (emit-store-field! st type ptr off value)
  (emit! st 'store #f type ptr (core-i off) value))

(define (emit-control-global-get! st label name)
  (define id (new-vreg! st val-type 'value name))
  (emit! st 'global-get #f (core-v id) (core-g label))
  (core-v id))

(define (emit-control-global-set! st label value)
  (emit! st 'global-set #f (core-g label) value))

(define (emit-state-vreg! st kind name)
  (define id (new-vreg! st raw-type 'raw name))
  (emit! st 'state-get #f kind (core-v id))
  (core-v id))

;; Call a closure value held in a frame slot with zero or more slot args.
(define (emit-app-slots! st rator-slot arg-slots name)
  (emit-safepoint! st)
  (define result-slot (new-temp-slot! st (string->symbol name)))
  (define ret-label (fresh-ret! st))
  (apply emit! st 'app #f
         (core-s result-slot) (core-s rator-slot)
         (append (map core-s arg-slots) (list ret-label)))
  result-slot)

;; ---------------------------------------------------------------------------
;; tagged constants and operand helpers

(define (literal->tagged d src)
  (cond
    [(boolean? d) (if d scheme-imm-true scheme-imm-false)]
    [(exact-integer? d) (scheme-tag-fixnum d)]
    [(eq? d 'nil) scheme-imm-null]
    [(null? d) scheme-imm-null]
    [(and (pair? d) (eq? (car d) 'char))
     (scheme-tag-char (char->integer (cadr d)))]
    [else
     (scheme-fail 'scheme-lower
                  (format "unsupported literal datum: ~a" d)
                  d src)]))

(define (ensure-vreg! st operand type kind name)
  (cond
    [(core-operand-vreg? operand) operand]
    [(core-operand-slot? operand)
     (define id (new-vreg! st type kind name))
     (emit! st 'load #f type (core-v id) operand (core-i 0))
     (core-v id)]
    [(core-operand-imm? operand)
     (define id (new-vreg! st type kind name))
     (emit! st 'const #f (core-v id) operand)
     (core-v id)]
    [(core-operand-global? operand)
     (define id (new-vreg! st type kind name))
     (emit! st 'const #f (core-v id) operand)
     (core-v id)]
    [else (error 'scheme-lower "bad operand: ~a" operand)]))

(define (store-slot! st slot operand)
  (emit! st 'store #f val-type (core-s slot) (core-i 0) operand))

(define (load-slot! st slot type kind name)
  (define id (new-vreg! st type kind name))
  (emit! st 'load #f type (core-v id) (core-s slot) (core-i 0))
  (core-v id))

;; ---------------------------------------------------------------------------
;; environment and boxed locations
;;
;; A location is (list kind slot) where kind is 'value or 'box.
;; For a box location the frame slot holds a box object pointer; reading or
;; writing the variable dereferences offset +8 of the box.

(define (env-lookup env key)
  (define p (assoc key env))
  (and p (cdr p)))

(define (env-extend env entries)
  (append entries env))

(define (value-loc slot) (list 'value slot))
(define (box-loc slot) (list 'box slot))
(define (loc-kind loc) (car loc))
(define (loc-slot loc) (cadr loc))

(define (emit-box-slot! st slot)
  ;; Wrap the value currently in `slot` in a box and replace the slot with the
  ;; box pointer.  The safepoint comes before the allocation point.
  (define ptr (emit-alloc-object! st 16 type-box 0))
  (emit! st 'store #f val-type ptr (core-i 8) (core-s slot))
  (store-slot! st slot ptr))

(define (emit-loc-read! st loc name)
  (cond
    [(eq? (loc-kind loc) 'value) (core-s (loc-slot loc))]
    [(eq? (loc-kind loc) 'box)
     (define box-v (load-slot! st (loc-slot loc) val-type 'value
                               (string->symbol (format "~a-box" name))))
     (define out (new-vreg! st val-type 'value
                            (string->symbol (format "~a-val" name))))
     (emit! st 'load #f val-type (core-v out) box-v (core-i 8))
     (core-v out)]
    [else (error 'scheme-lower "bad loc kind ~a" (loc-kind loc))]))

(define (emit-loc-write! st loc rhs)
  (cond
    [(eq? (loc-kind loc) 'value)
     (store-slot! st (loc-slot loc) rhs)]
    [(eq? (loc-kind loc) 'box)
     (define box-v (load-slot! st (loc-slot loc) val-type 'value "set-boxptr"))
     (emit! st 'store #f val-type box-v (core-i 8) rhs)]
    [else (error 'scheme-lower "bad loc kind ~a" (loc-kind loc))]))

;; ---------------------------------------------------------------------------
;; expression lowering

(define (lower-args-to-slots! ctx env st args)
  (for/list ([a (in-list args)])
    (define op (lower-expr! ctx env st a))
    (define slot (new-temp-slot! st 'arg))
    (store-slot! st slot op)
    slot))

(define (bind-loc! ctx st key slot)
  ;; A boxed local's frame slot holds the box pointer; wrap its initial value
  ;; in a fresh box before the slot becomes visible to the body.
  (if (closure-boxed? ctx key)
      (begin
        (emit-box-slot! st slot)
        (box-loc slot))
      (value-loc slot)))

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
    [(s-prim? e) (lower-prim! ctx env st e)]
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
  (define size (+ 16 (* 8 (length free-keys))))
  ;; Closure layout: +0 header, +8 code-desc, +16 free values.
  (define ptr (emit-alloc-object! st size type-closure 1))
  (emit! st 'store #f raw-type ptr (core-i 8)
         (core-c (scheme-code-desc-label lambda-label)))
  (for ([key (in-list free-keys)] [i (in-naturals)])
    (define loc (env-lookup env key))
    (unless loc
      (scheme-fail 'scheme-lower
                   "closure free variable is not in scope"
                   key (s-lambda-src lam)))
    (emit! st 'store #f val-type ptr (core-i (+ 16 (* 8 i)))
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
;; primitives (tagged fixnum/boolean subset + box operations)

(define (raw-arg! st slot name)
  (define val-v (load-slot! st slot val-type 'value name))
  (define raw-id (new-vreg! st raw-type 'raw (string->symbol (format "~a-raw" name))))
  (emit! st 'binop #f 'sar (core-v raw-id) val-v (core-i 3))
  (core-v raw-id))

(define (tag-fixnum! st raw-op)
  (define sh-id (new-vreg! st val-type 'value "fix-sh"))
  (emit! st 'binop #f 'shl (core-v sh-id) raw-op (core-i 3))
  (define res-id (new-vreg! st val-type 'value "fix-tag"))
  (emit! st 'binop #f 'or (core-v res-id) (core-v sh-id) (core-i 1))
  (core-v res-id))

(define (tag-bool! st raw-op)
  (define sh-id (new-vreg! st val-type 'value "bool-sh"))
  (emit! st 'binop #f 'shl (core-v sh-id) raw-op (core-i 3))
  (define res-id (new-vreg! st val-type 'value "bool-tag"))
  (emit! st 'binop #f 'or (core-v res-id) (core-v sh-id) (core-i 3))
  (core-v res-id))

(define (bool-eq! st a b)
  (define c-id (new-vreg! st raw-type 'raw "eq-raw"))
  (emit! st 'cmp #f 'eq (core-v c-id) a b)
  (tag-bool! st (core-v c-id)))

(define (lower-prim! ctx env st e)
  (define name (s-prim-name e))
  (define args (s-prim-args e))
  (define src (s-prim-src e))
  (define arg-slots (lower-args-to-slots! ctx env st args))
  (define (need n)
    (unless (= (length arg-slots) n)
      (scheme-fail 'scheme-lower
                   (format "~a expects ~a arguments" name n)
                   name src)))
  (case name
    [(+ - *)
     (need 2)
     (define a (raw-arg! st (car arg-slots) 'a))
     (define b (raw-arg! st (cadr arg-slots) 'b))
     (define raw (new-vreg! st raw-type 'raw "arith-raw"))
     (emit! st 'binop #f (case name [(+) 'add] [(-) 'sub] [(*) 'mul])
            (core-v raw) a b)
     (tag-fixnum! st (core-v raw))]
    [(quotient remainder)
     (need 2)
     (define a (raw-arg! st (car arg-slots) 'a))
     (define b (raw-arg! st (cadr arg-slots) 'b))
     (define raw (new-vreg! st raw-type 'raw "div-raw"))
     (emit! st 'binop #f (if (eq? name 'quotient) 'div 'rem)
            (core-v raw) a b)
     (tag-fixnum! st (core-v raw))]
    [(= < > <= >=)
     (need 2)
     (define a (raw-arg! st (car arg-slots) 'a))
     (define b (raw-arg! st (cadr arg-slots) 'b))
     (define raw (new-vreg! st raw-type 'raw "cmp-raw"))
     (emit! st 'cmp #f (case name
                         [(=) 'eq] [(<) 'lt] [(>) 'gt]
                         [(<=) 'le] [(>=) 'ge])
            (core-v raw) a b)
     (tag-bool! st (core-v raw))]
    [(eq?)
     (need 2)
     (define a (load-slot! st (car arg-slots) val-type 'value "eq-a"))
     (define b (load-slot! st (cadr arg-slots) val-type 'value "eq-b"))
     (bool-eq! st a b)]
    [(zero?)
     (need 1)
     (define a (raw-arg! st (car arg-slots) 'a))
     (define raw (new-vreg! st raw-type 'raw "zero-raw"))
     (emit! st 'cmp #f 'eq (core-v raw) a (core-i 0))
     (tag-bool! st (core-v raw))]
    [(not)
     (need 1)
     (define a (load-slot! st (car arg-slots) val-type 'value "not-a"))
     (bool-eq! st a (core-i scheme-imm-false))]
    [(box)
     (need 1)
     (define ptr (emit-alloc-object! st 16 type-box 0))
     (emit! st 'store #f val-type ptr (core-i 8) (core-s (car arg-slots)))
     ptr]
    [(unbox)
     (need 1)
     (define box-v (load-slot! st (car arg-slots) val-type 'value "unbox-box"))
     (define out (new-vreg! st val-type 'value "unbox-val"))
     (emit! st 'load #f val-type (core-v out) box-v (core-i 8))
     (core-v out)]
    [(set-box!)
     (need 2)
     (define box-v (load-slot! st (car arg-slots) val-type 'value "setbox-box"))
     (emit! st 'store #f val-type box-v (core-i 8) (core-s (cadr arg-slots)))
     (core-i scheme-imm-unspecified)]
    [(make-continuation-prompt-tag)
     (need 0)
     (define old-id (new-vreg! st val-type 'value "prompt-tag"))
     (emit! st 'global-get #f (core-v old-id) (core-g control-next-tag-label))
     (define next-id (new-vreg! st val-type 'value "next-prompt-tag"))
     (emit! st 'binop #f 'add (core-v next-id) (core-v old-id) (core-i 8))
     (emit-control-global-set! st control-next-tag-label (core-v next-id))
     (core-v old-id)]
    [(default-continuation-prompt-tag)
     (need 0)
     (core-i (scheme-tag-fixnum 0))]
    [(call-with-continuation-prompt)
     (need 3)
     (define proc-slot (car arg-slots))
     (define tag-slot (cadr arg-slots))
     (define handler-slot (caddr arg-slots))
     ;; Prompt layout: +8 tag, +16 handler, +24 parent, +32 winders,
     ;; +40 marks (value fields); +48 seg, +56 sfp-off, +64 resume-addr,
     ;; +72 flags (raw fields).
     (define parent-v (emit-control-global-get! st control-prompt-chain-label
                                                "prompt-parent"))
     (define winders-v (emit-control-global-get! st control-winders-label
                                                 "prompt-winders"))
     (define marks-v (emit-control-global-get! st control-marks-label
                                               "prompt-marks"))
     (define ptr (emit-alloc-object! st 80 type-prompt 0))
     (emit-store-field! st val-type ptr 8 (core-s tag-slot))
     (emit-store-field! st val-type ptr 16 (core-s handler-slot))
     (emit-store-field! st val-type ptr 24 parent-v)
     (emit-store-field! st val-type ptr 32 winders-v)
     (emit-store-field! st val-type ptr 40 marks-v)
     (define seg-v (emit-state-vreg! st 'seg "prompt-seg"))
     (define sfp-v (emit-state-vreg! st 'sfp-off "prompt-sfp-off"))
     (emit-store-field! st raw-type ptr 48 seg-v)
     (emit-store-field! st raw-type ptr 56 sfp-v)
     (emit-store-field! st raw-type ptr 64 (core-i 0))
     (emit-store-field! st raw-type ptr 72 (core-i 0))
     (define prompt-slot (new-temp-slot! st 'prompt-obj))
     (store-slot! st prompt-slot ptr)
     (emit-control-global-set! st control-prompt-chain-label ptr)
     (define result-slot (emit-app-slots! st proc-slot '() "prompt-result"))
     ;; Normal return: pop this prompt and deliver proc's value.
     (define obj-v (load-slot! st prompt-slot val-type 'value "prompt-obj"))
     (define parent-out (new-vreg! st val-type 'value "prompt-parent-out"))
     (emit! st 'load #f val-type (core-v parent-out) obj-v (core-i 24))
     (emit-control-global-set! st control-prompt-chain-label
                               (core-v parent-out))
     (core-s result-slot)]
    [(continuation-prompt-available?)
     (need 1)
     (define tag-slot (car arg-slots))
     (define result-slot (new-temp-slot! st 'prompt-available))
     (define cur-slot (new-temp-slot! st 'prompt-cur))
     (define loop-label (fresh-block-label! st))
     (define body-label (fresh-block-label! st))
     (define match-label (fresh-block-label! st))
     (define next-label (fresh-block-label! st))
     (define done-label (fresh-block-label! st))
     (store-slot! st result-slot (core-i scheme-imm-false))
     (define chain-v (emit-control-global-get! st control-prompt-chain-label
                                               "prompt-chain"))
     (store-slot! st cur-slot chain-v)
     (emit-term! st 'jump #f loop-label)
     (start-block! st loop-label)
     (define cur-v (load-slot! st cur-slot val-type 'value "prompt-cur"))
     (define live-flag (new-vreg! st raw-type 'raw "prompt-live"))
     (emit! st 'cmp #f 'ne (core-v live-flag) cur-v
            (core-i scheme-imm-false))
     (emit-term! st 'brnz #f (core-v live-flag) body-label done-label)
     (start-block! st body-label)
     (define cur-b (load-slot! st cur-slot val-type 'value "prompt-cur"))
     (define tag-field (new-vreg! st val-type 'value "prompt-tag"))
     (emit! st 'load #f val-type (core-v tag-field) cur-b (core-i 8))
     (define tag-v (load-slot! st tag-slot val-type 'value "prompt-tag-query"))
     (define eq-flag (new-vreg! st raw-type 'raw "prompt-tag-eq"))
     (emit! st 'cmp #f 'eq (core-v eq-flag)
            (core-v tag-field) tag-v)
     (emit-term! st 'brnz #f (core-v eq-flag) match-label next-label)
     (start-block! st match-label)
     (store-slot! st result-slot (core-i scheme-imm-true))
     (emit-term! st 'jump #f done-label)
     (start-block! st next-label)
     (define cur-n (load-slot! st cur-slot val-type 'value "prompt-cur"))
     (define parent-field (new-vreg! st val-type 'value "prompt-parent"))
     (emit! st 'load #f val-type (core-v parent-field) cur-n (core-i 24))
     (store-slot! st cur-slot (core-v parent-field))
     (emit-term! st 'jump #f loop-label)
     (start-block! st done-label)
     (core-s result-slot)]
    [(%with-continuation-mark)
     (need 3)
     (define key-slot (car arg-slots))
     (define val-slot (cadr arg-slots))
     (define thunk-slot (caddr arg-slots))
     ;; Mark layout: +8 key, +16 val, +24 parent.
     (define parent-v (emit-control-global-get! st control-marks-label
                                                "mark-parent"))
     (define ptr (emit-alloc-object! st 32 type-mark 0))
     (emit-store-field! st val-type ptr 8 (core-s key-slot))
     (emit-store-field! st val-type ptr 16 (core-s val-slot))
     (emit-store-field! st val-type ptr 24 parent-v)
     (define mark-slot (new-temp-slot! st 'mark-obj))
     (store-slot! st mark-slot ptr)
     (emit-control-global-set! st control-marks-label ptr)
     (define result-slot (emit-app-slots! st thunk-slot '() "mark-result"))
     (define obj-v (load-slot! st mark-slot val-type 'value "mark-obj"))
     (define parent-out (new-vreg! st val-type 'value "mark-parent-out"))
     (emit! st 'load #f val-type (core-v parent-out) obj-v (core-i 24))
     (emit-control-global-set! st control-marks-label (core-v parent-out))
     (core-s result-slot)]
    [(continuation-mark-set-first)
     (need 2)
     (define key-slot (car arg-slots))
     (define default-slot (cadr arg-slots))
     (define result-slot (new-temp-slot! st 'mark-result))
     (define cur-slot (new-temp-slot! st 'mark-cur))
     (define loop-label (fresh-block-label! st))
     (define body-label (fresh-block-label! st))
     (define match-label (fresh-block-label! st))
     (define next-label (fresh-block-label! st))
     (define done-label (fresh-block-label! st))
     (store-slot! st result-slot (core-s default-slot))
     (define chain-v (emit-control-global-get! st control-marks-label "marks"))
     (store-slot! st cur-slot chain-v)
     (emit-term! st 'jump #f loop-label)
     (start-block! st loop-label)
     (define cur-v (load-slot! st cur-slot val-type 'value "mark-cur"))
     (define live-flag (new-vreg! st raw-type 'raw "mark-live"))
     (emit! st 'cmp #f 'ne (core-v live-flag) cur-v
            (core-i scheme-imm-false))
     (emit-term! st 'brnz #f (core-v live-flag) body-label done-label)
     (start-block! st body-label)
     (define cur-b (load-slot! st cur-slot val-type 'value "mark-cur"))
     (define key-field (new-vreg! st val-type 'value "mark-key"))
     (emit! st 'load #f val-type (core-v key-field) cur-b (core-i 8))
     (define key-v (load-slot! st key-slot val-type 'value "mark-key-query"))
     (define eq-flag (new-vreg! st raw-type 'raw "mark-key-eq"))
     (emit! st 'cmp #f 'eq (core-v eq-flag)
            (core-v key-field) key-v)
     (emit-term! st 'brnz #f (core-v eq-flag) match-label next-label)
     (start-block! st match-label)
     (define cur-m (load-slot! st cur-slot val-type 'value "mark-cur"))
     (define val-field (new-vreg! st val-type 'value "mark-val"))
     (emit! st 'load #f val-type (core-v val-field) cur-m (core-i 16))
     (store-slot! st result-slot (core-v val-field))
     (emit-term! st 'jump #f done-label)
     (start-block! st next-label)
     (define cur-n (load-slot! st cur-slot val-type 'value "mark-cur"))
     (define parent-field (new-vreg! st val-type 'value "mark-parent"))
     (emit! st 'load #f val-type (core-v parent-field) cur-n (core-i 24))
     (store-slot! st cur-slot (core-v parent-field))
     (emit-term! st 'jump #f loop-label)
     (start-block! st done-label)
     (core-s result-slot)]
    [(dynamic-wind)
     (need 3)
     (define pre-slot (car arg-slots))
     (define thunk-slot (cadr arg-slots))
     (define post-slot (caddr arg-slots))
     (emit-app-slots! st pre-slot '() "wind-pre")
     ;; Winder layout: +8 pre, +16 post, +24 parent, +32 depth(raw).
     (define parent-v (emit-control-global-get! st control-winders-label
                                                "winder-parent"))
     (define ptr (emit-alloc-object! st 40 type-winder 0))
     (emit-store-field! st val-type ptr 8 (core-s pre-slot))
     (emit-store-field! st val-type ptr 16 (core-s post-slot))
     (emit-store-field! st val-type ptr 24 parent-v)
     (emit-store-field! st raw-type ptr 32 (core-i 0))
     (define winder-slot (new-temp-slot! st 'winder-obj))
     (store-slot! st winder-slot ptr)
     (emit-control-global-set! st control-winders-label ptr)
     (define result-slot (emit-app-slots! st thunk-slot '() "wind-result"))
     (define obj-v (load-slot! st winder-slot val-type 'value "winder-obj"))
     (define parent-out (new-vreg! st val-type 'value "winder-parent-out"))
     (emit! st 'load #f val-type (core-v parent-out) obj-v (core-i 24))
     (emit-control-global-set! st control-winders-label (core-v parent-out))
     (emit-app-slots! st post-slot '() "wind-post")
     (core-s result-slot)]
    [else
     (scheme-fail 'scheme-lower
                  (format "unsupported primitive: ~a" name)
                  name src)]))

;; ---------------------------------------------------------------------------
;; function / module lowering

(define (finish-fun! st label name params ret meta src)
  (emit-term! st 'ret #f ret)
  (define blocks (reverse (lstate-blocks-rev st)))
  (make-core-fun label name params val-type
                 (reverse (lstate-vregs-rev st))
                 (reverse (lstate-slots-rev st))
                 'entry blocks src meta))

(define (lower-function ctx fun)
  (define fun-label (scheme-fun-label fun))
  (define st (make-lstate fun-label))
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

(define (lower-closure-fun ctx entry)
  (define lam (lambda-entry-node entry))
  (define info (lambda-entry-info entry))
  (define label (lambda-info-label info))
  (define free-keys (lambda-info-free-keys info))
  (define st (make-lstate label))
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

(define (lower-global g)
  (define init (scheme-global-init g))
  (unless (s-lit? init)
    (scheme-fail 'scheme-lower
                 "v1 module global initializer must be an immediate literal"
                 (scheme-global-name g) (scheme-global-src g)))
  (make-core-global (scheme-global-label g)
                    val-type
                    (core-i (literal->tagged (s-lit-datum init) (s-lit-src init)))))

(define (lower-scheme-module mod)
  (with-scheme-diagnostics
   (lambda ()
     (define ctx (analyze-scheme-closures mod))
     (define funs
       (for/list ([f (in-list (scheme-module-funs mod))])
         (lower-function ctx f)))
     (define closure-funs
       (for/list ([entry (in-list (closure-entries ctx))])
         (lower-closure-fun ctx entry)))
     (define user-globals
       (for/list ([g (in-list (scheme-module-globals mod))])
         (lower-global g)))
     (define control-globals
       (list (make-core-global control-prompt-chain-label val-type
                               (core-i scheme-imm-false))
             (make-core-global control-winders-label val-type
                               (core-i scheme-imm-false))
             (make-core-global control-marks-label val-type
                               (core-i scheme-imm-false))
             (make-core-global control-next-tag-label val-type
                               (core-i (scheme-tag-fixnum 2)))))
     (values (make-core-module (scheme-module-path mod)
                               (append user-globals control-globals)
                               (append funs closure-funs))
             '()))))
