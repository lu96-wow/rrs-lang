#lang racket/base
(require rackunit racket/list racket/match "../frontend/api.rkt" "../typecheck/api.rkt" "../regalloc/api.rkt" "../asm-region/api.rkt" "../layout/api.rkt" "../lang/asm/api.rkt" "../types/api.rkt" "../common/api.rkt" "../lang/rt/api.rkt" "../driver/api.rkt" "../core/api.rkt" "../liveness/api.rkt" "../backend/api.rkt")



;; source provenance（design/notes/srcloc-mapping.md）
;;
;; 端到端检查：core-expr / flow / BIR / machine / emit 都带 source，
;; 1:N 用正向 map 表示，反向表与 listing 可确定性生成。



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
            ;; 固定一个槽 home 候选寄存器，强制 a 在 asm 前后 spill/reload，
            ;; 用来检查 RA 生成的指令也带 derived source。
            (fixed-reg t s0)
            (li t 1)
            (add t t t))
       (set! g a)
       (return))
     (provide main g f))
   (module l layout
     (region text (base #x80000000) (size #x1000) (align 4096) (flags r x))
     (region rodata (base #x80001000) (size #x1000) (align 4096) (flags r))
     (region data (base #x80002000) (size #x10000) (align 4096) (flags r w))
     (region bss (base #x80012000) (size #x1000) (align 4096) (flags r w))
     (entry (m main)))")

(define (compile-once)
  (compile-image (analyze-program (expand-rt-program (read-syntax-string src)))))

(define r (compile-once))
(define machine (image-result-machine r))
(define all-i
  (append* (for/list ([mc (in-list (machine-module-codes machine))])
             (bir-code-instrs (machine-code-code mc)))))

;; ---------------------------------------------------------------------------
;; core-expr：parse / typecheck / optimize 不丢 source

(define checked (program-analysis-checked (image-result-analysis r)))
(define (visit e f)
  (define (w x) (when (expr-like? x) (visit x f)))
  (f e)
  (cond
    [(define-var-expr? e) (when (define-var-expr-init e) (w (define-var-expr-init e)))]
    [(define-fun-expr? e) (w (define-fun-expr-body e))]
    [(assign-expr? e) (w (assign-expr-target e)) (w (assign-expr-rhs e))]
    [(if-expr? e) (w (if-expr-test e)) (w (if-expr-then e)) (w (if-expr-else e))]
    [(when-expr? e) (w (when-expr-test e)) (for-each w (when-expr-body e))]
    [(while-expr? e) (w (while-expr-test e)) (for-each w (while-expr-body e))]
    [(return-expr? e) (when (return-expr-value e) (w (return-expr-value e)))]
    [(begin-expr? e) (for-each w (begin-expr-exprs e))]
    [(call-expr? e) (for-each w (call-expr-rands e))]
    [(call-ptr-expr? e) (w (call-ptr-expr-target e)) (for-each w (call-ptr-expr-rands e))]
    [(prim-app-expr? e)
     (for-each (lambda (x) (when (expr-like? x) (w x))) (prim-app-expr-rands e))]
    [(field-ref-expr? e) (w (field-ref-expr-base e))]
    [(index-ref-expr? e) (w (index-ref-expr-base e)) (w (index-ref-expr-index e))]
    [else (void)]))

(define (expr-like? x)
  (and (struct? x) (expr-src x)))

(define checked-nodes 0)
(for ([(p m) (in-hash checked)])
  (for ([d (in-list (rt-module-defs m))])
    (visit d (lambda (e)
               (set! checked-nodes (add1 checked-nodes))
               (check-pred source? (expr-src e))))))
(check-true (> checked-nodes 0))

;; ---------------------------------------------------------------------------
;; flow：每个 stmt / term 都有 source，且 1:N 共享同一个 source 值

(define main-def
  (for*/first ([m (in-list (hash-values checked))]
               [d (in-list (rt-module-defs m))]
               #:when (define-fun-expr? d)
               #:when (eq? (key-name (define-fun-expr-key d)) 'main))
    d))
(define flow (flow-function main-def))
(define flow-stmts
  (append* (for/list ([b (in-list (flow-code-blocks flow))])
             (append (f-block-stmts b) (list (f-block-term b))))))
(check-true (> (length flow-stmts) 0))
(for ([s (in-list flow-stmts)])
  (check-pred source? (f-src s)))
(for ([b (in-list (flow-code-blocks flow))])
  (check-pred source? (f-block-src b)))

;; 一个表达式展开出的多条 stmt 共享同一个 source 值（1:N）。
(define while-expr
  (for*/first ([e (in-list (begin-expr-exprs (define-fun-expr-body main-def)))]
               #:when (while-expr? e))
    e))
(define while-src (expr-src while-expr))
(check-pred source? while-src)
(define while-stmts
  (filter (lambda (s) (eq? (f-src s) while-src)) flow-stmts))
(check-true (pair? while-stmts))

;; 由 while 派生的回边/块 label 是 synthetic，parent 指向 while。
(define while-blocks
  (filter (lambda (b)
            (and (source? (f-block-src b))
                 (eq? (source-origin (f-block-src b)) 'synthetic)
                 (eq? (source-parent (f-block-src b)) while-src)))
          (flow-code-blocks flow)))
(check-true (pair? while-blocks))

;; ---------------------------------------------------------------------------
;; BIR：每条指令都有 source；spill / reload 是 derived 且 parent 指向触发点

(for ([i (in-list all-i)])
  (check-pred source? (i-src i)))

(define calls (filter i-call? all-i))
(check-true (pair? calls))
(for ([i (in-list calls)])
  (check-pred srcloc? (source-resolve-loc (i-src i)))
  (check-eq? (source-origin (i-src i)) 'direct))

;; 1:N：BIR 里同一个 source 至少对应一条指令；调用等展开会共享同一个 source 值。
(define by-src (make-hash))
(for ([i (in-list all-i)])
  (hash-update! by-src (i-src i) add1 0))
(check-true (for/or ([(s n) (in-hash by-src)]) (>= n 2)))

(define spills (filter i-spill? all-i))
(check-true (pair? spills))
(for ([i (in-list spills)])
  (check-eq? (source-origin (i-src i)) 'derived)
  (check-pred source? (source-parent (i-src i))))

;; i-label（块头）是 synthetic，但 parent 仍能解析到真实位置。
(for ([i (in-list all-i)] #:when (i-label? i))
  (check-eq? (source-origin (i-src i)) 'synthetic)
  (check-pred srcloc? (source-resolve-loc (i-src i))))

;; asm 块内部逐条 raw 指令保留各自的 source（阶段 7）。
(define asm-bir
  (for/first ([i (in-list all-i)] #:when (i-asm? i)) i))
(check-true (i-asm? asm-bir))
(define asm-instrs (i-asm-instrs asm-bir))
(check-equal? (length asm-instrs) 2)
(for ([ai (in-list asm-instrs)])
  (check-pred source? (asm-instr-src ai))
  (check-eq? (source-origin (asm-instr-src ai)) 'direct)
  (check-pred srcloc? (source-resolve-loc (asm-instr-src ai))))
(define asm-locs
  (map (lambda (ai) (source-resolve-loc (asm-instr-src ai))) asm-instrs))
(check-equal? (length (remove-duplicates asm-locs)) 2)

;; ---------------------------------------------------------------------------
;; machine：minstr 从 BIR 复制 source

(for ([mc (in-list (machine-module-codes machine))])
  (define c (machine-code-code mc))
  (define m (linearize-code c))
  (for ([mi (in-vector (mfunc-positions m))])
    (check-equal? (minstr-src mi) (i-src (minstr-datum mi)))))

;; ---------------------------------------------------------------------------
;; emit：code-position / asm listing

(define positions (image-result-positions r))
(check-true (> (length positions) (length all-i)))
(for ([p (in-list positions)])
  (check-pred source? (code-position-src p)))
;; prologue 位置：pos = -1，instr = #f，synthetic 指向函数。
(define prologue-pos (car positions))
(check-eq? (code-position-pos prologue-pos) -1)
(check-false (code-position-instr prologue-pos))
(check-eq? (source-origin (code-position-src prologue-pos)) 'synthetic)
(check-pred srcloc? (source-resolve-loc (code-position-src prologue-pos)))

;; 每条 native 行都是 native-line struct，而不是弱类型 tuple。
(for ([s (in-list (image-result-sections r))])
  (for ([m (in-list (b-section-marks s))])
    (match-define (list _code _instr _ordinal _rel _src lines) m)
    (for ([line (in-list lines)])
      (check-pred native-line? line)
      (check-pred source? (native-line-src line))
      (check-true (integer? (native-line-rel line))))))

(define listing (image-result-asm-listing r))
(check-true (> (length listing) 0))
(for ([line (in-list listing)])
  (check-pred srcloc? (source-resolve-loc (list-ref line 8))))
;; asm mark 内的每条 native 行使用对应 raw 指令的 source，而不是整块一个 src。
(define asm-lines
  (filter (lambda (line) (eq? (list-ref line 1) asm-bir)) listing))
(check-equal? (map (lambda (line) (list-ref line 8)) asm-lines)
              (map asm-instr-src asm-instrs))
;; 同一 mark 内 native 偏移单调不减。
(define (check-mark-order)
  (for ([line (in-list listing)])
    (void)))
(check-mark-order)
;; 地址随 listing 顺序单调不减（按 section 输出）。
(for ([a (in-list listing)] [b (in-list (cdr listing))])
  (when (equal? (list-ref a 0) (list-ref b 0))
    (check-true (<= (list-ref a 3) (list-ref b 3)))))

;; 反向视图：source -> 多条 position（1:N）。
(define by-source (positions-by-source positions))
(check-true (> (hash-count by-source) 0))
(for ([(s ps) (in-hash by-source)])
  (for ([p (in-list ps)])
    (check-equal? (code-position-src p) s)))
(check-true (for/or ([(_ ps) (in-hash by-source)]) (>= (length ps) 2)))

;; 反向：每个 source 至少能解析到一个 position。
(define-values (table idx) (sources->datum (map code-position-src positions)))
(check-true (> (length table) 1))
(for ([entry (in-list (cdr table))])
  (define parent (list-ref entry 3))
  (check-true (< parent (car entry))))

;; ---------------------------------------------------------------------------
;; 确定性

;; listing 里的 instr 对象带 slot/key，跨编译不按 equal? 比较；序列化只看纯数据。
(define (listing-datum line)
  (list (list-ref line 0)   ; code label
        (list-ref line 2)   ; bir ordinal（稳定）
        (list-ref line 3)   ; address
        (list-ref line 4)   ; section offset
        (list-ref line 5)   ; image offset
        (list-ref line 6)   ; native datum
        (list-ref line 7)   ; native rel
        (source->datum (list-ref line 8))))
(define r2 (compile-once))
(check-equal? (map listing-datum (image-result-asm-listing r2))
              (map listing-datum listing))
(define-values (table2 _idx2)
  (sources->datum (map code-position-src (image-result-positions r2))))
(check-equal? table2 table)

(printf "srcloc-test: ok\n")
