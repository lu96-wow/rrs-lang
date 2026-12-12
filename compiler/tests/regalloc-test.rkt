#lang racket/base
(require rackunit racket/list "../frontend/api.rkt" "../typecheck/api.rkt" "../liveness/api.rkt" "../regalloc/api.rkt" "../asm-region/api.rkt" "../layout/api.rkt" "../backend/api.rkt" "../lang/rt/api.rkt" "../lang/asm/api.rkt" "../types/api.rkt" "../common/api.rkt" "../driver/api.rkt" "../core/api.rkt")



;; 寄存器分区与槽分配不变量。
;;
;; 重点是防止 t4/t5/t6 这类 emitter scratch 再次被当作槽 home。



(define (distinct? xs)
  (= (length xs) (length (remove-duplicates xs))))

(check-true (distinct? slot-home-registers))
(check-true (distinct? asm-region-registers))
(check-true (distinct? asm-spill-scratch-registers))
(check-true (distinct? emitter-scratch-registers))
(check-true (distinct? fixed-role-registers))

(check-true (register-sets-disjoint? slot-home-registers emitter-scratch-registers))
(check-true (register-sets-disjoint? slot-home-registers asm-region-registers))
(check-true (register-sets-disjoint? slot-home-registers fixed-role-registers))
(check-true (register-sets-disjoint? asm-region-registers fixed-role-registers))
(check-true (register-sets-disjoint? asm-spill-scratch-registers fixed-role-registers))
(check-true (register-sets-disjoint? asm-spill-scratch-registers slot-home-registers))
(check-true (register-sets-disjoint? asm-spill-scratch-registers asm-region-registers))
(check-true (register-sets-disjoint? emitter-scratch-registers fixed-role-registers))

;; t4/t5 明确属于 emitter scratch。
(check-true (and (memq 'x29 emitter-scratch-registers) #t))
(check-true (and (memq 'x30 emitter-scratch-registers) #t))
(check-false (and (memq 'x29 slot-home-registers) #t))
(check-false (and (memq 'x30 slot-home-registers) #t))

;; 实际分配结果只能落在分区表允许的 home 集合里。
(define src
  "(module m rt
     (define-fun main () void
       (define-var (s64 a) 1)
       (define-var (s64 b) 2)
       (define-var (s64 c) 0)
       (set! c (+ a b))
       (return))
     (provide main))")

(define pa (analyze-program (expand-rt-program (read-syntax-string src))))
(define checked (hash-ref (program-analysis-checked pa) 'm))
(define allocated (assign-slot-registers (verify-module (lower-module checked))))
(define homes
  (append*
   (for/list ([mc (in-list (machine-module-codes allocated))])
     (for/list ([(s p) (in-hash (slot-allocation-regs
                                 (machine-code-slot-alloc mc)))])
       p))))

(check-true (pair? homes))
(for ([p (in-list homes)])
  (check-true (and (memq p slot-home-registers) #t))
  (check-false (and (memq p emitter-scratch-registers) #t)))

(printf "regalloc-test: ok\n")
