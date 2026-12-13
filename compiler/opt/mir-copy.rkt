#lang racket/base

;; 拷贝传播：把 `mov d, s` 之后所有对 d 的**读**换成 s，让这条 mov 变成死代码
;; （交给 dce 删除）。设计见 design/notes/optimize.md §7。
;;
;; v1 的保守条件（都满足才传播）：
;;   1. d 在函数内只有一个 def —— 就是这条 mov（⇒ d 不可能在它之前被读）；
;;   2. d 的**所有** use 都在同一个块里（跨块 use 需要支配关系，v1 不做）；
;;   3. s 要么没有 def（参数），要么唯一 def 就在**同一个块**（⇒ 值稳定）；
;;   4. 该块里没有 `asm`（asm vreg 的身份只在 region 内，不能改名）。
;;
;; 值的稳定性不依赖“寄存器”语义：vreg 的值由它的 def 决定，单 def 的 vreg
;; 在 def 之后处处同值，所以这里不需要 kill（call/asm 也不会改变 vreg 的值）。

(provide copy-prop-mir-code
         copy-prop-mir-module)

(require racket/list
         "../common/api.rkt"
         "../mir/api.rkt")

;; 递归替换操作数里的 vreg（vreg -> vreg）。
(define (subst-operand x subst)
  (cond
    [(m-vreg? x)
     (define s (hash-ref subst (m-vreg-v x) #f))
     (if s (m-vreg s) x)]
    [(pair? x) (cons (subst-operand (car x) subst) (subst-operand (cdr x) subst))]
    [(vector? x) (for/vector ([y (in-vector x)]) (subst-operand y subst))]
    [(hash? x) (for/hash ([(k y) (in-hash x)]) (values k (subst-operand y subst)))]
    [else x]))

(define (instrs+term b)
  (append (mir-block-instrs b) (if (mir-block-term b) (list (mir-block-term b)) '())))

(define (copy-prop-mir-code c)
  (define blocks (mir-code-blocks c))

  ;; ---- 分析：def 次数、def 所在块、use 所在块 ----
  (define defcount (make-hasheq))
  (define def-block (make-hasheq))
  (define use-blocks (make-hasheq))
  (for ([b (in-list blocks)])
    (define label (mir-block-label b))
    (for ([i (in-list (instrs+term b))])
      (define-values (u d) (mir-instr-use-def i))
      (for ([v (in-list d)])
        (when (mir-vreg? v)
          (hash-update! defcount v add1 0)
          (hash-set! def-block v label)))
      (for ([v (in-list u)])
        (when (mir-vreg? v)
          (hash-update! use-blocks v
                        (lambda (ls) (if (memq label ls) ls (cons label ls)))
                        '())))))

  (define (single-def? v) (= 1 (hash-ref defcount v 0)))
  (define (uses-only-in? v label)
    (for/and ([l (in-list (hash-ref use-blocks v '()))]) (eq? l label)))
  (define (stable-source? v label)
    (or (zero? (hash-ref defcount v 0))                 ; 参数：没有 def
        (and (single-def? v) (eq? (hash-ref def-block v #f) label))))

  ;; ---- 逐块传播（subst 不跨块）----
  (define (propagate-block b)
    (define label (mir-block-label b))
    (define asm? (for/or ([i (in-list (instrs+term b))])
                   (eq? (mir-instr-op i) 'asm)))
    (define subst (make-hasheq))
    (define (root s) (let loop ([x s])
                       (define t (hash-ref subst x #f))
                       (if t (loop t) x)))
    (define (propagatable? i)
      (and (eq? (mir-instr-op i) 'mov)
           (let ([dst (car (mir-instr-args i))]
                 [src (cadr (mir-instr-args i))])
             (and (m-vreg? dst) (m-vreg? src)
                  (let ([dv (m-vreg-v dst)] [sv (m-vreg-v src)])
                    (and (single-def? dv)
                         (uses-only-in? dv label)
                         (stable-source? sv label)))))))
    (define new-instrs
      (if asm?
          (mir-block-instrs b)
          (let loop ([xs (mir-block-instrs b)] [out '()])
            (cond
              [(null? xs) (reverse out)]
              [else
               (define i (car xs))
               (cond
                 [(propagatable? i)
                  (define dv (m-vreg-v (car (mir-instr-args i))))
                  (define sv (m-vreg-v (cadr (mir-instr-args i))))
                  (hash-set! subst dv (root sv))
                  (loop (cdr xs) out)]
                 [else
                  (loop (cdr xs)
                        (cons (struct-copy mir-instr i
                                           [args (subst-operand (mir-instr-args i) subst)])
                              out))])]))))
    (define term (mir-block-term b))
    (define new-term
      (and term
           (struct-copy mir-instr term
                        [args (subst-operand (mir-instr-args term) subst)])))
    (mir-block label new-instrs new-term (mir-block-src b)))

  (struct-copy mir-code c
               [blocks (for/list ([b (in-list blocks)]) (propagate-block b))]))

(define (copy-prop-mir-module m)
  (mir-module (mir-module-path m)
              (mir-module-globals m)
              (for/list ([c (in-list (mir-module-codes m))]) (copy-prop-mir-code c))))
