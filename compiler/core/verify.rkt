#lang racket/base

;; BIR 类型/宽度校验（0018 的自然宽度设计）
;;
;; 这一层不重新做类型推断：所有信息都来自 slot.type / bir-code.ret /
;; global.type / lambda-ptr 签名。它只检查 BIR 各指令在“宽度 + 类型类”上
;; 是否自洽，防止 lower 或后端在窄宽度/指针/转换上悄悄错位。
;;
;; 定位：lower 之后，regalloc / asm-region / backend 之前。

(provide verify-module)

(require racket/list
         racket/match
         "../common/api.rkt"
         "bir.rkt"
         "frame.rkt"
         "../types/api.rkt")

(define (verify-module m)
  (define codes (bir-module-codes m))
  (define by-sym
    (for/hash ([c (in-list codes)])
      (values (bir-code-sym c) c)))
  (define by-global
    (for/hash ([g (in-list (bir-module-globals m))])
      (values (bir-global-label g) (bir-global-type g))))
  (for ([c (in-list codes)])
    (verify-code c by-sym by-global))
  m)

;; ---------------------------------------------------------------------------
;; 小工具

(define (err c fmt . args)
  (apply error 'bir-verify (string-append (format "~a: " (bir-code-label c)) fmt) args))

(define (slot-type! c x what)
  (cond
    [(slot? x) (slot-type x)]
    [else (err c "~a: expected a slot, got ~a" what x)]))

(define (type->str t) (type->string t))

(define (storage-width! c t what)
  (define n (type-size t))
  (unless n (err c "~a: type ~a has no storage width" what (type->str t)))
  n)

(define (same-type! c expected actual what)
  (unless (check-core-equal? (type->check-core expected) (type->check-core actual))
    (err c "~a: expected ~a, got ~a" what (type->str expected) (type->str actual))))

(define (same-width! c a b what)
  (unless (= (storage-width! c a what) (storage-width! c b what))
    (err c "~a: width mismatch ~a vs ~a"
         what (type->str a) (type->str b))))

(define (aggregate-type? t) (or (type-struct? t) (type-array? t)))
(define (no-aggregate! c t what)
  (when (aggregate-type? t)
    (err c "~a: aggregate type ~a cannot be used as a value" what (type->str t))))

(define (integer?* x) (exact-integer? x))

(define (operand-type c x what)
  (cond
    [(slot? x) (slot-type x)]
    [(integer?* x) #f]
    [else (err c "~a: expected slot or integer, got ~a" what x)]))

(define (same-or-imm! c expected x what)
  (define at (operand-type c x what))
  (when at (same-type! c expected at what)))

(define (bool-slot! c x what)
  (define t (slot-type! c x what))
  (unless (type-bool? t)
    (err c "~a: expected bool, got ~a" what (type->str t))))

(define (void-or-never? t) (or (type-void? t) (type-never? t)))

;; ---------------------------------------------------------------------------
;; 一个 code

(define (verify-code c by-sym by-global)
  (verify-params c)
  (for ([i (in-list (bir-code-instrs c))])
    (verify-instr c i by-sym by-global)))

(define (verify-params c)
  (define seen (make-hash))
  (for ([p (in-list (bir-code-params c))])
    (unless (slot? p) (err c "parameter is not a slot: ~a" p))
    (when (hash-has-key? seen p)
      (err c "duplicate parameter slot ~a" p))
    (hash-set! seen p #t)
    (no-aggregate! c (slot-type p) "parameter")))

;; ---------------------------------------------------------------------------
;; 指令

(define (verify-instr c i by-sym by-global)
  (cond
    [(i-label? i) (void)]
    [(i-jump? i) (void)]

    [(i-brz? i) (bool-slot! c (i-brz-a i) "brz condition")]
    [(i-brnz? i) (bool-slot! c (i-brnz-a i) "brnz condition")]

    [(i-const? i)
     (verify-const c i)]

    [(i-mov? i)
     (define dt (slot-type! c (i-mov-dst i) "mov dst"))
     (define st (slot-type! c (i-mov-src i) "mov src"))
     (no-aggregate! c dt "mov dst")
     (no-aggregate! c st "mov src")
     (same-width! c dt st "mov")]

    [(i-binop? i) (verify-binop c i)]
    [(i-norm? i) (verify-norm c i)]
    [(i-cmp? i) (verify-cmp c i)]

    [(i-load? i)
     (define t (i-load-type i))
     (no-aggregate! c t "load type")
     (same-type! c t (slot-type! c (i-load-dst i) "load dst") "load dst")
     (same-type! c ptr-type (slot-type! c (i-load-addr i) "load addr") "load addr")
     (same-or-imm! c (int-type-by-name 'b64) (i-load-off i) "load offset")]

    [(i-store? i)
     (define t (i-store-type i))
     (no-aggregate! c t "store type")
     (same-type! c t (slot-type! c (i-store-src i) "store src") "store src")
     (same-type! c ptr-type (slot-type! c (i-store-addr i) "store addr") "store addr")
     (same-or-imm! c (int-type-by-name 'b64) (i-store-off i) "store offset")]

    [(i-addrof? i)
     (same-type! c ptr-type (slot-type! c (i-addrof-dst i) "addrof dst") "addrof dst")]

    [(i-addr? i)
     (same-type! c ptr-type (slot-type! c (i-addr-dst i) "addr dst") "addr dst")
     (same-type! c ptr-type (slot-type! c (i-addr-base i) "addr base") "addr base")
     (same-or-imm! c (int-type-by-name 'b64) (i-addr-off i) "addr offset")]

    [(i-global-get? i)
     (define gt (or (hash-ref by-global (i-global-get-label i) #f)
                    (err c "unknown global ~a" (i-global-get-label i))))
     (same-type! c gt (slot-type! c (i-global-get-dst i) "global-get dst") "global-get dst")]

    [(i-global-set? i)
     (define gt (or (hash-ref by-global (i-global-set-label i) #f)
                    (err c "unknown global ~a" (i-global-set-label i))))
     (same-type! c gt (slot-type! c (i-global-set-src i) "global-set src") "global-set src")]

    [(i-call? i) (verify-call c i by-sym)]
    [(i-call-ptr? i) (verify-call-ptr c i)]
    [(i-tailcall? i) (verify-tailcall c i by-sym)]
    [(i-tailcall-ptr? i) (verify-tailcall-ptr c i)]
    [(i-ret? i) (verify-ret c i)]
    [(i-trap? i)
     (unless (integer?* (i-trap-code i))
       (err c "trap code must be an integer: ~a" (i-trap-code i)))]
    [(i-alloc? i)
     (same-type! c ptr-type (slot-type! c (i-alloc-dst i) "alloc dst") "alloc dst")
     (define sz (i-alloc-size i))
     (unless (or (integer?* sz)
                 (and (slot? sz)
                      (check-core-equal? (type->check-core (slot-type sz))
                                    (type->check-core (int-type-by-name 'b64)))))
       (err c "alloc size must be integer or b64 slot: ~a" sz))]
    [(i-asm? i) (verify-asm c i)]
    [(i-spill? i) (void)]       ; 由 RA 插入；slot.type 已在别处校验
    [(i-reload? i) (void)]
    [else (err c "unknown BIR instruction: ~a" i)]))

;; ---------------------------------------------------------------------------
;; const / mov / norm / cmp / binop

(define (verify-const c i)
  (define dt (slot-type! c (i-const-dst i) "const dst"))
  (no-aggregate! c dt "const dst")
  (define op (i-const-op i))
  (cond
    [(integer?* op)
     ;; 整数字面量可以是整数/addr/bool/lambda-ptr 的语料，由 slot-store 截断。
     ;; addr 的 0 是 ptr-null；lambda-ptr 的地址常量也可来自整数。
     (define dc (type->check-core dt))
     (unless (or (check-bnum? dc) (check-bool? dc) (check-lambda-ptr? dc))
       (err c "integer const to unsupported slot ~a" (type->str dt)))]
    [(and (pair? op) (memq (car op) '(image lambda-desc)))
     (unless (= 8 (storage-width! c dt "const address"))
       (err c "address const requires an 8-byte slot, got ~a" (type->str dt)))]
    [else (unless (= 8 (storage-width! c dt "const label"))
            (err c "label const requires an 8-byte slot, got ~a" (type->str dt)))]))

(define (verify-norm c i)
  (define t (i-norm-type i))
  (unless (check-bnum? (type->check-core t))
    (err c "norm target must be integer, got ~a" (type->str t)))
  (same-type! c t (slot-type! c (i-norm-dst i) "norm dst") "norm dst")
  (define st (slot-type! c (i-norm-src i) "norm src"))
  (unless (check-bnum? (type->check-core st))
    (err c "norm src must be integer, got ~a" (type->str st))))

(define (verify-cmp c i)
  (same-type! c bool-type (slot-type! c (i-cmp-dst i) "cmp dst") "cmp dst")
  (define a (operand-type c (i-cmp-a i) "cmp a"))
  (define b (operand-type c (i-cmp-b i) "cmp b"))
  (when (and a b) (same-type! c a b "cmp operands")))

(define (verify-binop c i)
  (define op (i-binop-op i))
  (define dt (slot-type! c (i-binop-dst i) "binop dst"))
  (define a (i-binop-a i))
  (define b (i-binop-b i))
  (define at (operand-type c a "binop a"))
  (define bt (operand-type c b "binop b"))
  (no-aggregate! c dt "binop dst")
  (case op
    [(add sub)
     (cond
       ;; ptr-add / ptr-sub: dst is address-compatible, a is address-compatible,
       ;; b has b64 core.  `addr` and `b64` share that core.
       [(and (check-address? (type->check-core dt))
             at (check-address? (type->check-core at)))
        (when bt (same-type! c (int-type-by-name 'b64) bt "ptr arithmetic offset"))]
       ;; ptr-diff: dst=s64, a/b are address-compatible.
       [(and (check-core-equal? (type->check-core dt)
                           (type->check-core (int-type-by-name 's64)))
             at bt
             (check-address? (type->check-core at))
             (check-address? (type->check-core bt)))
        (void)]
       [else
        (when at (same-type! c dt at "binop a"))
        (when bt (same-type! c dt bt "binop b"))])]

    [(* mul div rem divu remu)
     (when at (same-type! c dt at "binop a"))
     (when bt (same-type! c dt bt "binop b"))]

    [(and or xor)
     (cond
       [(integer?* b)
        ;; 掩码/规范化：value-tag/foreign? 是 val -> 窄整数；
        ;; 允许 dst 比 a 窄，但不能比 a 宽。
        (when at
          (unless (or (check-core-equal? (type->check-core dt) (type->check-core at))
                      (and (check-bnum? (type->check-core dt))
                           (check-bnum? (type->check-core at))
                           (<= (storage-width! c dt "bitop dst")
                               (storage-width! c at "bitop a"))))
            (err c "bitop ~a: incompatible dst ~a and a ~a"
                 op (type->str dt) (type->str at))))]
       [else
        (when at (same-type! c dt at "binop a"))
        (when bt (same-type! c dt bt "binop b"))])]

    [(shl shr sar sll srl sra)
     ;; 普通 shl/shr/sar 同宽；sext/zext 的内部序列允许 dst 比源宽。
     (when at
       (unless (and (check-bnum? (type->check-core dt))
                    (check-bnum? (type->check-core at))
                    (<= (storage-width! c at "shift a")
                        (storage-width! c dt "shift dst")))
         (err c "shift ~a: incompatible dst ~a and a ~a"
              op (type->str dt) (type->str at))))
     (when bt (same-type! c (int-type-by-name 'b64) bt "shift amount"))]

    [else (err c "unknown binop ~a" op)]))

;; ---------------------------------------------------------------------------
;; call / ret

(define (check-params! c callee rands)
  (define params (bir-code-params callee))
  (unless (= (length params) (length rands))
    (err c "call arity mismatch: ~a vs ~a" (length rands) (length params)))
  (for ([r (in-list rands)] [p (in-list params)])
    (same-type! c (slot-type p) (slot-type! c r "call rand") "call argument")))

(define (check-result! c callee dst)
  (define ret (bir-code-ret callee))
  (cond
    [(void-or-never? ret)
     (when dst (err c "call to ~a returns ~a but has a result slot"
                    (bir-code-label callee) (type->str ret)))]
    [else
     (unless dst
       (err c "call to ~a returns ~a but has no result slot"
            (bir-code-label callee) (type->str ret)))
     (same-type! c ret (slot-type! c dst "call dst") "call result")]))

(define (verify-call c i by-sym)
  (define callee (or (hash-ref by-sym (i-call-sym i) #f)
                     (err c "call to unknown code ~a" (i-call-sym i))))
  (check-params! c callee (i-call-rands i))
  (check-result! c callee (i-call-dst i)))

(define (verify-call-ptr c i)
  (define tt (slot-type! c (i-call-ptr-target i) "call-ptr target"))
  (unless (type-lambda-ptr? tt)
    (err c "call-ptr target is not lambda-ptr: ~a" (type->str tt)))
  (define params (lambda-ptr-params tt))
  (define rands (i-call-ptr-rands i))
  (unless (= (length params) (length rands))
    (err c "call-ptr arity mismatch: ~a vs ~a" (length rands) (length params)))
  (for ([r (in-list rands)] [p (in-list params)])
    (same-type! c p (slot-type! c r "call-ptr rand") "call-ptr argument"))
  (define ret (lambda-ptr-result tt))
  (define dst (i-call-ptr-dst i))
  (cond
    [(void-or-never? ret)
     (when dst (err c "call-ptr returns ~a but has a result slot" (type->str ret)))]
    [else
     (unless dst (err c "call-ptr returns ~a but has no result slot" (type->str ret)))
     (same-type! c ret (slot-type! c dst "call-ptr dst") "call-ptr result")]))

(define (verify-tailcall c i by-sym)
  (define callee (or (hash-ref by-sym (i-tailcall-sym i) #f)
                     (err c "tailcall to unknown code ~a" (i-tailcall-sym i))))
  (check-params! c callee (i-tailcall-rands i)))

(define (verify-tailcall-ptr c i)
  (define tt (slot-type! c (i-tailcall-ptr-target i) "tailcall-ptr target"))
  (unless (type-lambda-ptr? tt)
    (err c "tailcall-ptr target is not lambda-ptr: ~a" (type->str tt)))
  (define params (lambda-ptr-params tt))
  (define rands (i-tailcall-ptr-rands i))
  (unless (= (length params) (length rands))
    (err c "tailcall-ptr arity mismatch: ~a vs ~a" (length rands) (length params)))
  (for ([r (in-list rands)] [p (in-list params)])
    (same-type! c p (slot-type! c r "tailcall-ptr rand") "tailcall-ptr argument")))

(define (verify-ret c i)
  (define ret (bir-code-ret c))
  (define v (i-ret-value i))
  (cond
    [(void-or-never? ret)
     (when v (err c "ret of ~a function has a value" (type->str ret)))]
    [else
     (unless v (err c "ret of ~a function has no value" (type->str ret)))
     (same-type! c ret (slot-type! c v "ret value") "ret value")]))

;; ---------------------------------------------------------------------------
;; asm bind

(define (verify-asm c i)
  (define seen (make-hash))
  (for ([b (in-list (i-asm-bind i))])
    (match-define (list v mode key type) b)
    (unless (symbol? v) (err c "asm vreg must be a symbol: ~a" v))
    (when (hash-has-key? seen v)
      (err c "duplicate asm vreg ~a" v))
    (hash-set! seen v #t)
    (unless (memq mode '(in out inout temp))
      (err c "bad asm bind mode ~a" mode))
    (no-aggregate! c type "asm vreg")
    (if (eq? mode 'temp)
        (when key (err c "temp vreg ~a must not bind an rt slot" v))
        (let ([st (slot-type! c key (format "asm bind ~a" v))])
          (same-type! c type st (format "asm bind ~a" v))))))
