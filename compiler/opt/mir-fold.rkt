#lang racket/base

;; MIR 常量折叠 + 立即数落地。设计见 design/notes/optimize.md。
;;
;; 三件事（其余优化不在本层，见文档 §6）：
;;   1. 立即数落地：单 def 的 `li v, k` 在操作数位置换成 `m-imm k`；
;;   2. 单指令折叠：常量×常量、恒等式、`norm` 常量、常量分支、`mov d,d`；
;;   3. 死 def：改写后 0 use 的 `li` / `lea-frame` 删除。
;;
;; 不变量：
;;   OPT1 语义保持（除零/溢出/移位越界不折叠）
;;   OPT2 不改变控制流（只把常量分支改成无条件）
;;   OPT3 幂等         OPT4 确定（不引入新 vreg）
;;   OPT5 立即数只落在 emit 支持的槽位
;;   OPT6 被删指令没有 use
;;   OPT7 src/origin 按文档 §3 的规则：操作数落地不改 src；改写用 derived + 原 origin

(provide fold-mir-module
         fold-mir-code)

(require racket/list
         racket/match
         "../common/api.rkt"
         "../types/api.rkt"
         "../mir/api.rkt")

;; ---------------------------------------------------------------------------
;; 立即数的 64 位语义

(define mask64 #xFFFFFFFFFFFFFFFF)

(define (to-u64 k) (bitwise-and k mask64))
(define (to-s64 k)
  (define m (to-u64 k))
  (if (>= m #x8000000000000000) (- m #x10000000000000000) m))

;; 常量二元运算；#f = 不折叠（保持运行期语义，OPT1）。
(define (const-binop op a b)
  (case op
    [(add) (to-s64 (+ a b))]
    [(sub) (to-s64 (- a b))]
    [(mul) (to-s64 (* a b))]
    [(div) (and (not (zero? b))
                (not (and (= a (- (expt 2 63))) (= b -1)))
                (to-s64 (quotient a b)))]
    [(rem) (and (not (zero? b))
                (not (and (= a (- (expt 2 63))) (= b -1)))
                (to-s64 (remainder a b)))]
    [(divu) (and (not (zero? b)) (to-s64 (quotient (to-u64 a) (to-u64 b))))]
    [(remu) (and (not (zero? b)) (to-s64 (remainder (to-u64 a) (to-u64 b))))]
    [(and) (to-s64 (bitwise-and a b))]
    [(or) (to-s64 (bitwise-ior a b))]
    [(xor) (to-s64 (bitwise-xor a b))]
    ;; 移位按 RISC-V 语义取 n & 63，与寄存器路径一致。
    [(shl) (to-s64 (arithmetic-shift (to-u64 a) (bitwise-and b 63)))]
    [(shr) (to-s64 (arithmetic-shift (to-u64 a) (- (bitwise-and b 63))))]
    [(sar) (to-s64 (arithmetic-shift a (- (bitwise-and b 63))))]
    [else #f]))

;; i-norm 的常量化：与 emit-norm 的 shl+shr 序列等价。
(define (normalize-imm k t)
  (cond
    [(type-bool? t) (if (zero? k) 0 1)]
    [(int-type? t)
     (define w (bnum-width t))
     (cond
       [(= w 64) (to-s64 k)]
       [else
        (define limit (expt 2 w))
        (define m (bitwise-and (to-u64 k) (sub1 limit)))
        (if (and (bnum-signed? t) (>= m (expt 2 (sub1 w))))
            (- m limit)
            m)])]
    [else #f]))

;; ---------------------------------------------------------------------------
;; 折叠

(define (same-vreg? a b)
  (and (m-vreg? a) (m-vreg? b) (eq? (m-vreg-v a) (m-vreg-v b))))

(define (imm-is? k x) (and x (= k x)))

(define (fold-mir-code c)
  (define consts (mir-vreg-constants c))
  (define (imm-of x)
    (cond
      [(m-imm? x) (m-imm-n x)]
      [(m-vreg? x) (hash-ref consts (m-vreg-v x) #f)]
      [else #f]))
  ;; 改写后的新指令：src 用 derived（OPT7），origin 保留。
  (define (derived i) (derived-source (mir-instr-src i)))
  (define (li-instr i dst n)
    (mir-instr 'li (list dst (m-imm n)) (derived i) (mir-instr-origin i)))
  (define (mov-instr i dst src)
    (mir-instr 'mov (list dst src) (derived i) (mir-instr-origin i)))
  ;; “把 x 变成 dst 的值”：立即数用 li，其余用 mov。
  (define (value-instr i dst x)
    (if (m-imm? x) (li-instr i dst (m-imm-n x)) (mov-instr i dst x)))

  ;; 尝试把常量搬进操作数（只在该位置 emit 支持时）。
  (define (fold-imm-operand x) (if (and (imm-of x) (not (m-imm? x))) (m-imm (imm-of x)) x))

  (define (rewrite-binop i)
    (match-define (list op d a b) (mir-instr-args i))
    (define ia (imm-of a))
    (define ib (imm-of b))
    (define a* (fold-imm-operand a))
    (define b* (fold-imm-operand b))
    (define folded (struct-copy mir-instr i [args (list op d a* b*)]))
    (cond
      ;; 常量 × 常量
      [(and ia ib)
       (define k (const-binop op ia ib))
       (if k (list (li-instr i d k)) (list folded))]
      [else
       (or (identity-binop i op d a* b* ia ib)
           (list folded))]))

  (define (identity-binop i op d a b ia ib)
    (define (keep x) (list (value-instr i d x)))
    (define (konst k) (list (li-instr i d k)))
    (case op
      [(add) (cond [(imm-is? 0 ib) (keep a)]
                   [(imm-is? 0 ia) (keep b)]
                   [else #f])]
      [(sub) (cond [(imm-is? 0 ib) (keep a)]
                   [(same-vreg? a b) (konst 0)]
                   [else #f])]
      [(mul) (cond [(imm-is? 1 ib) (keep a)]
                   [(imm-is? 1 ia) (keep b)]
                   [(or (imm-is? 0 ia) (imm-is? 0 ib)) (konst 0)]
                   [else #f])]
      [(and) (cond [(imm-is? -1 ia) (keep b)]
                   [(imm-is? -1 ib) (keep a)]
                   [(or (imm-is? 0 ia) (imm-is? 0 ib)) (konst 0)]
                   [(same-vreg? a b) (keep a)]
                   [else #f])]
      [(or) (cond [(imm-is? 0 ia) (keep b)]
                  [(imm-is? 0 ib) (keep a)]
                  [(or (imm-is? -1 ia) (imm-is? -1 ib)) (konst -1)]
                  [(same-vreg? a b) (keep a)]
                  [else #f])]
      [(xor) (cond [(imm-is? 0 ia) (keep b)]
                   [(imm-is? 0 ib) (keep a)]
                   [(same-vreg? a b) (konst 0)]
                   [else #f])]
      [(shl shr sar) (cond [(imm-is? 0 ib) (keep a)] [else #f])]
      [else #f]))

  (define (rewrite-norm i)
    (match-define (list d s (m-type t)) (mir-instr-args i))
    (define is (imm-of s))
    (cond
      [is (define k (normalize-imm is t))
           (if k (list (li-instr i d k))
               (list (struct-copy mir-instr i [args (list d (m-imm is) (m-type t))])))]
      [(and (int-type? t) (= (bnum-width t) 64)) (list (mov-instr i d s))]
      [else (list i)]))

  (define (rewrite-off-imm i indices)
    (define args (mir-instr-args i))
    (define changed?
      (for/or ([idx (in-list indices)])
        (define x (list-ref args idx))
        (and (imm-of x) (not (m-imm? x)))))
    (if changed?
        (struct-copy mir-instr i
                     [args (for/list ([x (in-list args)] [idx (in-naturals)])
                             (if (memq idx indices) (fold-imm-operand x) x))])
        i))

  (define (rewrite-instr i)
    (case (mir-instr-op i)
      [(binop) (rewrite-binop i)]
      [(norm) (rewrite-norm i)]
      [(load) (list (rewrite-off-imm i '(3)))]      ; (type dst base off)
      [(store) (list (rewrite-off-imm i '(2)))]     ; (type base off src)
      [(lea) (list (rewrite-off-imm i '(2)))]       ; (dst base off)
      [(mov) (if (equal? (car (mir-instr-args i)) (cadr (mir-instr-args i)))
                 '()
                 (list i))]
      [else (list i)]))

  ;; term：常量条件 → 无条件跳转 / fallthrough。
  (define (rewrite-term t)
    (match t
      [(? not) #f]
      [(mir-instr 'brz (list a label) src origin)
       (define k (imm-of a))
       (cond [(and k (zero? k)) (mir-instr 'jump (list label) (derived t) origin)]
             [k #f]
             [else t])]
      [(mir-instr 'brnz (list a label) src origin)
       (define k (imm-of a))
       (cond [(and k (not (zero? k))) (mir-instr 'jump (list label) (derived t) origin)]
             [k #f]
             [else t])]
      [_ t])) 

  ;; 1) 改写
  (define c1
    (struct-copy mir-code c
                 [blocks
                  (for/list ([b (in-list (mir-code-blocks c))])
                    (mir-block (mir-block-label b)
                               (append* (for/list ([i (in-list (mir-block-instrs b))])
                                          (rewrite-instr i)))
                               (and (mir-block-term b) (rewrite-term (mir-block-term b)))
                               (mir-block-src b)))]))
  ;; 2) 统计 use（只看 use 位置，不含 def）
  (define used (make-hasheq))
  (for ([i (in-list (mir-code-instrs c1))])
    (define-values (u _d) (mir-instr-use-def i))
    ;; use-def 里的 vreg 是裸 mir-vreg（不是 m-vreg 包装）。
    (for ([v (in-list u)]) (when (mir-vreg? v) (hash-set! used v #t))))
  ;; 3) 删除死 def：`li` / `lea-frame` 的 dst 没有任何 use。
  (define (dead-def? i)
    (case (mir-instr-op i)
      [(li lea-frame)
       (define dst (car (mir-instr-args i)))
       (and (m-vreg? dst) (not (hash-has-key? used (m-vreg-v dst))))]
      [else #f]))
  (struct-copy mir-code c1
               [blocks
                (for/list ([b (in-list (mir-code-blocks c1))])
                  (mir-block (mir-block-label b)
                             (for/list ([i (in-list (mir-block-instrs b))]
                                        #:unless (dead-def? i))
                               i)
                             (mir-block-term b)
                             (mir-block-src b)))]))

(define (fold-mir-module m)
  (mir-module (mir-module-path m)
              (mir-module-globals m)
              (for/list ([c (in-list (mir-module-codes m))]) (fold-mir-code c))))
