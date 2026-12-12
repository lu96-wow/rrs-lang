#lang racket/base

(require rackunit
         racket/list
         racket/match
         "../frontend/api.rkt"
         "../driver/api.rkt"
         "../driver/runtime-files.rkt"
         "../lang/rt/api.rkt"
         "../backend/api.rkt"
         "../common/api.rkt"
         "../core/api.rkt"
         "../mir/api.rkt")

;; MIR 并行后端的端到端编译。当前不切换默认 driver，只验证：
;;   - BIR -> select -> barrier -> abi -> allocate -> MIR sections -> image
;;   - 最终 MIR 无 vreg/fresh
;;   - image / code-map / asm listing 都有内容

(define (compile-mir files)
  (define forms (read-program-files (append runtime-source-files files)))
  (define pa (analyze-program (expand-rt-program forms)))
  (compile-image pa))

(define (check-image files)
  (define r (compile-mir files))
  (define img (image-result-image r))
  (check-true (bytes? img))
  (check-true (> (bytes-length img) 0))
  (check-true (integer? (image-result-entry r)))
  (verify-mir-module (image-result-machine r) #:final? #t)
  (define code-map (image-result-code-map r))
  (check-true (> (hash-count code-map) 0))
  ;; code-map 的 key 仍是 BIR 指令；MIR emit 通过 origin 回填。
  (check-true
   (for/or ([k (in-hash-keys code-map)])
     (and (pair? k) (i-binop? (cadr k)))))
  (check-true (pair? (image-result-asm-listing r))))

(check-image (list "examples/rt/runtime-base.rt"))
(check-image (list "examples/rt/count.rt"))
(check-image (list "examples/rt/array.rt"))
(check-image (list "examples/rt/value-struct.rt"))
(check-image (list "examples/rt/app.rt"
                   "examples/rt/lib.rt"
                   "examples/rt/uart-map.rt"))
(check-image (list "examples/rt/uart-bind.rt"
                   "examples/rt/uart-bind-map.rt"))

;; MIR 参数 prologue：alloc-zero 的第一个 native 行为应从 s11 参数槽
;; load 到分配后的寄存器；第一个 MIR 指令是 finalize 生成的 mir-load。
(define rb (compile-mir (list "examples/rt/runtime-base.rt")))
(define alloc-zero-mir
  (for/first ([c (in-list (mir-module-codes (image-result-machine rb)))]
              #:when (and (memq 'alloc-zero (mir-code-label c)) #t))
    c))
(check-true (mir-code? alloc-zero-mir))
(define first-instr
  (for*/first ([b (in-list (mir-code-blocks alloc-zero-mir))]
               #:when (eq? (mir-block-label b) (mir-code-entry alloc-zero-mir))
               [i (in-list (mir-block-instrs b))])
    i))
(check-true (mir-instr? first-instr))
(check-eq? (mir-instr-op first-instr) 'load)
(match (mir-instr-args first-instr)
  [(list _ (m-preg p) (m-frame s) (m-imm 0))
   (check-true (symbol? p))
   (check-true (eq? (slot-name s) 'n))]
  [_ (fail "unexpected alloc-zero prologue")])

;; MIR source-map：key 回填到 BIR i-asm，asm-listing 保留 raw/native source。
(define ar (compile-mir (list "examples/rt/asm.rt")))
(define acm (image-result-code-map ar))
(define asm-key
  (for/first ([k (in-hash-keys acm)]
              #:when (and (pair? k) (i-asm? (cadr k))))
    k))
(check-true (pair? asm-key))
(define asm-pos (hash-ref acm asm-key))
(check-true (code-position? asm-pos))
(check-true (source? (code-position-src asm-pos)))
(check-true
 (for/or ([e (in-list (image-result-asm-listing ar))])
   (and (pair? e) (source? (last e)))))

(printf "mir-image-test: ok\n")
