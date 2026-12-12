#lang racket/base
(require rackunit racket/list "../frontend/api.rkt" "../typecheck/api.rkt" "../regalloc/api.rkt" "../asm-region/api.rkt" "../layout/api.rkt" "../lang/rt/api.rkt" "../lang/asm/api.rkt" "../types/api.rkt" "../common/api.rkt" "../driver/api.rkt" "../core/api.rkt" "../liveness/api.rkt" "../backend/api.rkt")



;; machine：CFG liveness / SlotIndex / live interval。



(define src
  "(module rt rt
     (provide underflow)
     (define-fun underflow () void (return)))
   (module m rt
     (require rt)
     (bind-rt-entry main)
     (define-var (s64 g) 0)
     (define-fun f ((s64 x)) s64
       (if (< x 3) (return (+ x 1)) (return 0)))
     (define-fun main () void
       (define-var (s64 a) 0)
       (while (< a 3)
         (set! a (f a)))
       (asm (bind ((temp t (s64))))
            (effects)
            (li t 1))
       (set! g a)
       (return))
     (provide main g f))
   (module l layout
     (region text (base #x80000000) (size #x1000) (align 4096) (flags r x))
     (region rodata (base #x80001000) (size #x1000) (align 4096) (flags r))
     (region data (base #x80002000) (size #x10000) (align 4096) (flags r w))
     (region bss (base #x80012000) (size #x1000) (align 4096) (flags r w))
     (entry (m main)))")

(define r (compile-image (analyze-program (expand-rt-program (read-syntax-string src)))))
(define mc
  (for/first ([mc (in-list (machine-module-codes (image-result-machine r)))]
              #:when (equal? (bir-code-label (machine-code-code mc)) '(m main)))
    mc))
(define code (machine-code-code mc))
(define alloc (machine-code-slot-alloc mc))
(check-true (bir-code? code))

(define m (linearize-code code))
(define lv (machine-liveness m))
(define intervals (live-intervals m lv))

;; 位置连续，块首尾一致。
(check-equal? (mblock-start (car (mfunc-blocks m))) 0)
(check-equal? (mblock-end (last (mfunc-blocks m)))
              (vector-length (mfunc-positions m)))
(for ([b (in-list (mfunc-blocks m))])
  (check-equal? (mblock-start b)
                (minstr-pos (car (mblock-instrs b))))
  (check-equal? (mblock-end b)
                (add1 (minstr-pos (last (mblock-instrs b))))))

;; 每个 live interval 都有至少一个 range；循环函数应出现多段或跨块区间。
(check-true (> (hash-count intervals) 0))
(for ([(slot li) (in-hash intervals)])
  (check-true (live-interval? li))
  (check-pred pair? (live-interval-ranges li)))
(check-true
 (for/or ([(slot li) (in-hash intervals)])
   (> (length (live-interval-ranges li)) 1)))

;; 至少有一个块有后继/回边，证明 liveness 是基于 CFG 的。
(check-true
 (for/or ([b (in-list (mfunc-blocks m))])
   (pair? (mblock-succs b))))

;; machine 位置可以通过 BIR 指令对象映射到最终镜像地址。
(define code-map (image-result-code-map r))
(check-true (> (hash-count code-map) 0))
(define sample
  (for/first ([mi (in-vector (mfunc-positions m))]
              #:unless (i-label? (minstr-datum mi)))
    mi))
(define mapped
  (hash-ref code-map (list (bir-code-label code) (minstr-datum sample)) #f))
(check-true (code-position? mapped))
(check-true (>= (code-position-address mapped) #x80000000))
(check-true (>= (code-position-section-offset mapped) 0))
(check-true (>= (code-position-image-offset mapped) 0))

;; asm 指令已经带 source srcloc，并进入 code-map。
(define asm-bir
  (for*/first ([b (in-list (bir-code-blocks code))]
               [i (in-list (bir-block-instrs b))]
               #:when (i-asm? i))
    i))
(check-true (i-asm? asm-bir))
(check-pred source? (i-asm-src asm-bir))
(check-pred srcloc? (source-resolve-loc (i-asm-src asm-bir)))
(define mapped-asm
  (hash-ref code-map (list (bir-code-label code) asm-bir) #f))
(check-true (code-position? mapped-asm))
(check-pred source? (code-position-src mapped-asm))
(check-pred srcloc? (source-resolve-loc (code-position-src mapped-asm)))

;; vasm 会替换 i-asm 对象；per-instruction home 表必须跟着新对象走。
(define asm-homes (slot-allocation-instr-homes alloc))
(when asm-homes
  (for* ([b (in-list (bir-code-blocks code))]
         [i (in-list (bir-block-instrs b))]
         #:when (i-asm? i))
    (check-true (hash-has-key? asm-homes i))))

(printf "machine-test: ok\n")
