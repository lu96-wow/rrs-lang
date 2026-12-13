#lang racket/base

;; DCE：删除“结果没人用且没有副作用”的指令，以及从 entry 不可达的块。
;; 设计见 design/notes/optimize.md §8。
;;
;; 纯指令白名单（可以删）：li mov lea lea-frame norm binop cmp
;; 明确不删：
;;   - `load`：可能是 MMIO/volatile（runtime 里就有 `(deref #x10000000 Uart)`）；
;;   - `store` / `copy-bytes` / `zero-bytes`：写内存；
;;   - `call*` / `tailcall` / `safepoint` / `save` / `restore`：屏障与副作用；
;;   - `asm`：不透明（effects/clobbers 由 asm-region 保证，不去猜）；
;;   - 控制流（jump/brz/brnz/ret/label）。
;;
;; 做法：先删不可达块，再按“use 计数”迭代删除死 def。
;; 用 use 计数而不是 liveness：这里的 vreg 基本是单 def，删一个 def 只会让
;; 更多 def 变成 0 use，迭代到不动点即可（上限保护 + 确定性）。

(provide dce-mir-code
         dce-mir-module)

(require racket/list
         "../common/api.rkt"
         "../mir/api.rkt")

(define max-dce-iterations 100)

(define (pure-op? op)
  (memq op '(li mov lea lea-frame norm binop cmp)))

;; 1) 不可达块删除：从 entry 走 CFG。
(define (drop-unreachable c)
  (define entry (mir-code-entry c))
  (define seen (make-hasheq))
  (let walk ([l entry])
    (unless (hash-has-key? seen l)
      (hash-set! seen l #t)
      (define b (for/first ([b (in-list (mir-code-blocks c))]
                            #:when (eq? (mir-block-label b) l))
                  b))
      (when b
        (for ([s (in-list (mir-successors c b))]) (walk s)))))
  (struct-copy mir-code c
               [blocks (for/list ([b (in-list (mir-code-blocks c))]
                                  #:when (hash-has-key? seen (mir-block-label b)))
                         b)]))

;; 2) 死 def 删除（迭代到不动点）。
(define (drop-dead-defs c)
  (define (uses-of code)
    (define h (make-hasheq))
    (for ([i (in-list (mir-code-instrs code))])
      (define-values (u _d) (mir-instr-use-def i))
      (for ([v (in-list u)]) (when (mir-vreg? v) (hash-set! h v #t))))
    h)
  (define (dead? i used)
    (and (pure-op? (mir-instr-op i))
         (let-values ([(_u d) (mir-instr-use-def i)])
           (and (pair? d)
                (for/and ([v (in-list d)])
                  (and (mir-vreg? v) (not (hash-has-key? used v))))))))
  (let loop ([code c] [n 0])
    (cond
      [(>= n max-dce-iterations) code]
      [else
       (define used (uses-of code))
       (define removed 0)
       (define blocks
         (for/list ([b (in-list (mir-code-blocks code))])
           (define kept
             (for/fold ([out '()]) ([i (in-list (mir-block-instrs b))])
               (if (dead? i used)
                   (begin (set! removed (add1 removed)) out)
                   (cons i out))))
           (mir-block (mir-block-label b) (reverse kept) (mir-block-term b)
                      (mir-block-src b))))
       (if (zero? removed)
           code
           (loop (struct-copy mir-code code [blocks blocks]) (add1 n)))])))

(define (dce-mir-code c)
  (drop-dead-defs (drop-unreachable c)))

(define (dce-mir-module m)
  (mir-module (mir-module-path m)
              (mir-module-globals m)
              (for/list ([c (in-list (mir-module-codes m))]) (dce-mir-code c))))
