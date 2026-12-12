#lang racket/base

(require rackunit racket/match
         racket/list
         racket/string
         "../common/api.rkt"
         "../types/api.rkt"
         "../core/api.rkt"
         "../frontend/api.rkt"
         "../driver/api.rkt"
         "../lang/rt/api.rkt"
         "../asm-region/api.rkt"
         "../backend/api.rkt"
         "../mir/api.rkt")

;; MIR 阶段 0/1：数据、select、verify。

(define s64 (int-type-by-name 's64))

(define (all-mir-instrs c)
  (append*
   (for/list ([b (in-list (mir-code-blocks c))])
     (append (mir-block-instrs b)
             (if (mir-block-term b) (list (mir-block-term b)) '())))))

(define (ops c) (map mir-instr-op (all-mir-instrs c)))

;; ---------------------------------------------------------------------------
;; 1. scalar/address/branch：candidate slot -> vreg；addr-taken slot -> frame

(define b (make-builder))
(define a (layout-add-param! b (make-key 'a) s64 "a"))
(define x (layout-add-temp! b s64 'x))
(define y (layout-add-temp! b s64 'y))
(define z (layout-add-temp! b s64 'z))
(define layout (layout-finish! b))

(define code
  (bir-code '(test mir) 'mir (list a) s64 layout 0
            (list (bir-block 0
                             (list (i-const x 7 #f)
                                   (i-addrof z x #f)
                                   (i-const y 3 #f)
                                   (i-binop 'add x x a #f)
                                   (i-binop 'add y y a #f))
                             (i-brz y 1 #f)
                             #f)
                  (bir-block 1 (list) (i-ret y #f) #f))
            #f))

(define mir0 (select-module (bir-module '(test) '() (list code))))
(verify-mir-module mir0)
(define c0 (car (mir-module-codes mir0)))
(define i0 (all-mir-instrs c0))
(define o0 (map mir-instr-op i0))

(check-not-false (memq 'lea-frame o0))
(check-not-false (memq 'load o0))
(check-not-false (memq 'store o0))
(check-not-false (memq 'binop o0))
(check-not-false (memq 'brz o0))

;; x 被 i-addrof 取地址 -> 非候选：binop 的 x 读写走 frame load/store。
(check-true
 (for/or ([i (in-list i0)] #:when (eq? (mir-instr-op i) 'load))
   (match (mir-instr-args i)
     [(list _ dst base off)
      (and (m-frame? base) (eq? (slot-name (m-frame-slot base)) 'x))]
     [_ #f])))
(check-true
 (for/or ([i (in-list i0)] #:when (eq? (mir-instr-op i) 'store))
   (match (mir-instr-args i)
     [(list _ base off src)
      (and (m-frame? base) (eq? (slot-name (m-frame-slot base)) 'x))]
     [_ #f])))

;; y 是候选 -> binop dst 是 value vreg。
(check-true
 (for/or ([i (in-list i0)] #:when (eq? (mir-instr-op i) 'binop))
   (match (mir-instr-args i)
     [(list op dst aa bb)
      (and (m-vreg? dst)
           (eq? (mir-vreg-kind (m-vreg-v dst)) 'value)
           (eq? (slot-name (m-frame-slot (mir-vreg-backup (m-vreg-v dst)))) 'y))]
     [_ #f])))

;; brz 的值必须是 vreg/imm，不能直接是 frame。
(check-true
 (match (mir-instr-args (mir-block-term (car (mir-code-blocks c0))))
   [(list v l) (and (m-vreg? v) (m-label? l))]
   [_ #f]))

;; MIR liveness：value/temp vreg 都能得到区间。
(define lv0 (mir-liveness c0))
(define ranges0 (mir-live-ranges c0 lv0))
(check-true (> (hash-count ranges0) 0))
(check-true
 (for/or ([(v rs) (in-hash ranges0)])
   (and (eq? (mir-vreg-kind v) 'value)
        (pair? rs))))

;; MIR allocate：spill 改写 + finalize 后不再有 vreg。
(define-values (alloc0 _loc0) (allocate-mir-code c0))
(verify-mir-code alloc0 #:final? #t)
(define alloc0-ops (ops alloc0))
(check-not-false (memq 'load alloc0-ops))
(check-not-false (memq 'store alloc0-ops))

;; ---------------------------------------------------------------------------
;; 2. call / tailcall 保留为 macro，但 dst/rands/ret-label 已经是 MIR 形状

(define b2 (make-builder))
(define x2 (layout-add-temp! b2 s64 'x2))
(define layout2 (layout-finish! b2))
(define callee
  (bir-code '(test callee) 'callee '() s64 layout2 0
            (list (bir-block 0 (list) (i-ret #f #f) #f))
            #f))
(define caller
  (bir-code '(test caller) 'caller '() s64 layout2 0
            (list (bir-block 0
                             (list (i-call x2 'callee '() 10 #f))
                             (i-ret x2 #f)
                             #f))
            #f))
(define mir1 (select-module (bir-module '(test) '() (list callee caller))))
(verify-mir-module mir1)
(define caller-mir
  (for/first ([c (in-list (mir-module-codes mir1))]
              #:when (eq? (mir-code-sym c) 'caller))
    c))
(define o1 (ops caller-mir))
(check-not-false (memq 'call o1))
(check-not-false (memq 'label o1))

;; ---------------------------------------------------------------------------
;; 2b. barrier save/restore + spill 改写

(define b3 (make-builder))
(define a3 (layout-add-param! b3 (make-key 'a3) s64 "a3"))
(define x3 (layout-add-temp! b3 s64 'x3))
(define layout3 (layout-finish! b3))
(define callee3
  (bir-code '(test callee3) 'callee3 '() s64 layout3 0
            (list (bir-block 0 (list) (i-ret #f #f) #f))
            #f))
(define caller3
  (bir-code '(test caller3) 'caller3 (list a3) s64 layout3 0
            (list (bir-block 0
                             (list (i-call x3 'callee3 '() 11 #f)
                                   (i-binop 'add x3 a3 a3 #f))
                             (i-ret x3 #f)
                             #f))
            #f))
(define mir3 (select-module (bir-module '(test) '() (list callee3 caller3))))
(define caller3-mir
  (for/first ([c (in-list (mir-module-codes mir3))]
              #:when (eq? (mir-code-sym c) 'caller3))
    c))
(define with-barrier (insert-barrier-saves caller3-mir))
(verify-mir-code with-barrier)
(define barrier-ops (ops with-barrier))
(check-not-false (memq 'save barrier-ops))
(check-not-false (memq 'restore barrier-ops))

(define save-i (for/first ([i (in-list (all-mir-instrs with-barrier))]
                            #:when (eq? (mir-instr-op i) 'save))
                  i))
(define a3-vreg (m-vreg-v (car (mir-instr-args save-i))))
(check-true (mir-vreg? a3-vreg))
;; barrier 的 save/restore 在 materialize 之后是普通 store/load（被 spill 的
;; vreg 则直接消失），最终 MIR 里不再出现 save/restore。
(define-values (with-spill-loc _loc3b) (allocate-mir-code with-barrier))
(verify-mir-code with-spill-loc #:final? #t)
(define spill-ops (ops with-spill-loc))
(check-false (memq 'save spill-ops))
(check-false (memq 'restore spill-ops))
(check-not-false (memq 'store spill-ops))

;; call macro 展开成显式 frame setup + call-jump。
(define mir3-exp (expand-mir-abi mir3))
(verify-mir-module mir3-exp)
(define caller3-exp
  (for/first ([c (in-list (mir-module-codes mir3-exp))]
              #:when (eq? (mir-code-sym c) 'caller3))
    c))
(define exp-ops (ops caller3-exp))
(check-false (memq 'call exp-ops))
(check-not-false (memq 'call-jump exp-ops))
(check-not-false (memq 'label exp-ops))

(define-values (caller3-alloc _loc3) (allocate-mir-code caller3-exp))
(verify-mir-code caller3-alloc #:final? #t)
(define caller3-ops (ops caller3-alloc))
(check-not-false (memq 'store caller3-ops))
(check-not-false (memq 'load caller3-ops))

;; ---------------------------------------------------------------------------
;; 2c. 高压：30 个 value vreg 同时 live，explain/select 必须 spill 一部分

(define b4 (make-builder))
(define p4 (layout-add-param! b4 (make-key 'p) s64 "p"))
(define vs4 (for/list ([i (in-range 30)])
              (layout-add-temp! b4 s64 (string->symbol (format "q~a" i)))))
(define layout4 (layout-finish! b4))
;; v 由参数算出（不是常量），spill 后必须真的 load/store，而不是 remat。
(define body4
  (append
   (for/list ([v (in-list vs4)] [i (in-naturals)])
     (i-binop 'add v p4 i #f))
   (for/list ([v (in-list vs4)])
     (i-binop 'add (car vs4) (car vs4) v #f))))
(define code4
  (bir-code '(test spill) 'spill (list p4) s64 layout4 0
            (list (bir-block 0 body4 (i-ret (car vs4) #f) #f))
            #f))
(define mir4 (select-module (bir-module '(test) '() (list code4))))
(verify-mir-module mir4)
(define-values (alloc4 _loc4) (allocate-mir-code (car (mir-module-codes mir4))))
(verify-mir-code alloc4 #:final? #t)
(define alloc4-ops (ops alloc4))
(check-not-false (memq 'load alloc4-ops))
(check-not-false (memq 'store alloc4-ops))

;; final MIR -> native（不含 call/tailcall macro）。
(define-values (native0 marks0)
  (emit-mir-code alloc0 (hash) (hash) (hash) #f #f #:asm-native vasm-instr->native))
(check-true (pair? native0))
(check-true (pair? marks0))
(check-true (for/or ([i (in-list native0)]) (not (i-label? i))))

;; ---------------------------------------------------------------------------
;; 3. asm：checked region -> mir-asm + bind vreg + 边界 move

(define asm-src #<<SRC
(module rt rt
  (provide underflow)
  (define-fun underflow () void (return)))
(module m rt
  (require rt)
  (bind-rt-entry main)
  (define-fun main () void
    (let (((s64 y) 65))
      (asm (bind ((inout y a) (temp t (s64))))
           (effects)
           (li t 1)
           (add a a t))
      (return)))
  (provide main))
SRC
)

(define asm-pa (analyze-program (expand-rt-program (read-syntax-string asm-src))))
(define asm-checked (hash-ref (program-analysis-checked asm-pa) 'm))
(define asm-bir (verify-module (lower-module asm-checked)))
(define asm-prep
  (prepare-asm-regions asm-bir
                       #:effects vasm-instr-effects
                       #:physical-register? vasm-physical-register?
                       #:normalize-preg normalize-physical-register))
(define asm-mir (select-module asm-bir #:asm-prep asm-prep))
(verify-mir-module asm-mir)
(define asm-c (car (mir-module-codes asm-mir)))
(define asm-ops (ops asm-c))
(check-not-false (memq 'asm asm-ops))
(check-true (>= (count (lambda (x) (eq? x 'mov)) asm-ops) 2))

;; mir-asm 的 name->vreg 必须包含 bind a/t。
(define asm-i (for/first ([i (in-list (all-mir-instrs asm-c))]
                           #:when (eq? (mir-instr-op i) 'asm))
                i))
(define (has-prefix-key? h prefix)
  (for/or ([k (in-hash-keys h)])
    (string-prefix? (symbol->string k) prefix)))
(check-true
 (match (mir-instr-args asm-i)
   [(list raw name->vreg uses defs clobbers)
    (and (hash? name->vreg)
         (has-prefix-key? name->vreg "a.")
         (has-prefix-key? name->vreg "t.")
         (andmap (lambda (v) (m-vreg? v)) (hash-values name->vreg)))]
   [_ #f]))
(check-not-false (memq 'asm-start asm-ops))
(check-not-false (memq 'asm-end asm-ops))

;; asm frame spill：21 个 temp 超过可分配寄存器，必须走 MIR spill 改写。
(define many-n 21)
(define many-names
  (for/list ([i (in-range many-n)]) (string->symbol (format "z~a" i))))
(define many-binds
  (string-join (map (lambda (v) (format "(temp ~a (s64))" v)) many-names) " "))
(define many-instrs
  (string-join
   (append
    (map (lambda (v) (format "(li ~a 0)" v)) many-names)
    (map (lambda (v) (format "(add ~a ~a ~a)" v v v)) many-names))
   " "))
(define many-src
  (format "(module rt rt (provide underflow) (define-fun underflow () void (return)))
(module m rt
  (require rt)
  (bind-rt-entry main)
  (define-fun main () void
    (asm (bind (~a)) (effects) ~a)
    (return))
  (provide main))
(module l layout
  (region text (base #x80000000) (size #x1000) (align 4096) (flags r x))
  (region rodata (base #x80001000) (size #x1000) (align 4096) (flags r))
  (region data (base #x80002000) (size #x10000) (align 4096) (flags r w))
  (region bss (base #x80012000) (size #x1000) (align 4096) (flags r w))
  (entry (m main)))" many-binds many-instrs))
(define many-pa (analyze-program (expand-rt-program (read-syntax-string many-src))))
(define many-checked (hash-ref (program-analysis-checked many-pa) 'm))
(define many-bir (verify-module (lower-module many-checked)))
(define many-prep
  (prepare-asm-regions many-bir
                       #:effects vasm-instr-effects
                       #:physical-register? vasm-physical-register?
                       #:normalize-preg normalize-physical-register))
(define many-mir (select-module many-bir #:asm-prep many-prep))
(define many-alloc (allocate-mir-module many-mir))
(verify-mir-module many-alloc #:final? #t)

;; asm macro 也能进入 MIR allocate/finalize（当前 asm vreg 若 spill，
;; 由显式 load/store 处理；fixed 保持 precolored）。
(define-values (asm-alloc _asmloc) (allocate-mir-code asm-c))
(verify-mir-code asm-alloc #:final? #t)

;; asm final MIR -> native：raw datum 通过 name->preg 重写。
(define asm-globals (mir-module-globals asm-mir))
(define asm-by-global
  (for/hash ([g (in-list asm-globals)])
    (values (bir-global-label g) (bir-global-type g))))
(define asm-by-sym (hash (mir-code-sym asm-alloc) asm-alloc))
(define asm-desc-of
  (hash (mir-code-sym asm-alloc) (append (mir-code-label asm-alloc) '(desc))))
(define-values (asm-native _asm-marks)
  (emit-mir-code asm-alloc asm-by-global asm-by-sym asm-desc-of #f #f
                 #:asm-native vasm-instr->native))
(check-true (pair? asm-native))


(printf "mir-test: ok\n")
