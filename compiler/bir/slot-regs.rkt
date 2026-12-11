#lang racket/base

;; BIR 全函数寄存器分配（槽 -> 物理寄存器 home）
;;
;; 这是完整的第一步：所有 raw、非取址的局部槽/参数槽都参与 liveness 与图着色。
;;   - 可分配寄存器：s0/s1/a1-a7/t4/t5（x8,x9,x11-x17,x29,x30）
;;   - 没有颜色：整个 live range 留在帧槽（spill 到内存）
;;   - 跨 call 的已分配槽：在 call 前 i-spill、call 后 i-reload
;;   - 参数槽：backend prologue 从帧槽装入 home 寄存器
;;   - asm 直接使用/ fixed-reg 到某个 home 寄存器时，该寄存器从可用集合移除
;;
;; 结果写入 bir-code.regs : hash slot -> preg。

(provide assign-slot-registers)

(require racket/list
         racket/match
         "../common/api.rkt"
         "../machine/api.rkt"
         "./bir-cfg.rkt")

(define (errorf fmt . args) (apply error 'bir-slot-regs fmt args))

;; 常规 BIR 发射不用的寄存器。s2-s6（x18-x22）留给 asm region 的 vreg 分配
;; （asm 块之间不共享 vreg）。
(define slot-registers '(x8 x9 x11 x12 x13 x14 x15 x16 x17 x29 x30))

(define (assign-slot-registers m)
  (struct-copy bir-module m
               [codes (for/list ([c (in-list (bir-module-codes m))])
                        (assign-code c))]))

(define (assign-code c)
  (define layout (bir-code-layout c))
  (define addr-taken (address-taken-slots c))
  ;; asm 的 fixed/clobber 不再从整个函数的 home 候选里删除；
  ;; 而是在 insert-clobber-spills 里按 live range 插入 spill/reload。
  (define available slot-registers)
  (define candidates (candidate-slots c layout addr-taken))
  (cond
    [(or (zero? (hash-count candidates)) (null? available)) c]
    [else
     ;; machine 视图：确定顺序 + CFG liveness + live intervals。
     (define m (linearize-code c))
     (define lv (machine-liveness m))
     (define intervals (live-intervals m lv))
     (define live-in (mliveness-live-in lv))
     (define live-out (mliveness-live-out lv))
     (define g (interference-from-intervals candidates intervals))
     (define regs (color-candidates candidates g available))
     (cond
       [(zero? (hash-count regs)) c]
       [else
        (struct-copy bir-code c
                     [blocks (insert-clobber-spills c live-in live-out candidates regs)]
                     [regs regs])])]))

;; ---------------------------------------------------------------------------
;; 候选槽

(define (address-taken-slots c)
  (define h (make-hash))
  (for* ([b (in-list (bir-code-blocks c))]
         [i (in-list (bir-block-instrs b))])
    (match i
      [(? i-addrof?)
       (define s (i-addrof-slot i))
       (when (slot? s) (hash-set! h s #t))]
      [_ (void)]))
  h)

;; 所有 raw 标量/ptr/lambda-ptr/bool 槽都可进入 RA。
;; home 寄存器保存该类型的 64 位 canonical 值：
;;   - slot-load 从 home 读：直接使用；
;;   - slot-store 到 home：按类型截断/规范化；
;;   - 内存路径由 backend 的类型感知 load/store 负责扩展/截断。
;; 聚合/val 不参与。
(define (register-slot? s addr-taken)
  (define t (slot-type s))
  (and (eq? (slot-region s) 'raw)
       (not (hash-has-key? addr-taken s))
       (or (int-type? t)
           (type-ptr? t)
           (type-lambda-ptr? t)
           (type-bool? t))))

(define (candidate-slots c layout addr-taken)
  (for/fold ([h (make-hash)])
            ([s (in-list (frame-layout-slots layout))])
    (when (register-slot? s addr-taken)
      (hash-set! h s #t))
    h))

;; ---------------------------------------------------------------------------
;; liveness

(define (candidate? candidates x)
  (and (slot? x) (hash-has-key? candidates x)))

(define (candidate-set candidates xs)
  (for/fold ([h (make-hash)])
            ([x (in-list xs)])
    (when (candidate? candidates x) (hash-set! h x #t))
    h))

(define (one-def x)
  (define h (make-hash))
  (hash-set! h x #t)
  h)

(define (instr-use-def candidates i)
  (define-values (u d) (bir-instr-use-def i))
  (values (candidate-set candidates u) (candidate-set candidates d)))

(define (term-use-def candidates t)
  (define-values (u d) (bir-term-use-def t))
  (values (candidate-set candidates u) (candidate-set candidates d)))

;; ---------------------------------------------------------------------------
;; 干涉图

;; ---------------------------------------------------------------------------
;; 着色

(define (slot-order-key s)
  (format "~a:~a" (slot-off s) (or (slot-name s) "")))

(define (color-candidates candidates g available)
  (greedy-color g available
                #:vertices (hash-keys candidates)
                #:vertex-key slot-order-key))

;; ---------------------------------------------------------------------------
;; call spill/reload

;; ---------------------------------------------------------------------------
;; clobber spill/reload
;;
;; call 和 asm 都可能破坏物理寄存器。这里在破坏点前 spill、后 reload
;; 那些 home 命中 clobber 且仍然 live 的槽。
;;
;; asm 的 out/inout 绑定不 spill：asm 自己负责更新该槽。
;; in 绑定仍按普通 live 槽处理；如果 home 被 asm 的 fixed 寄存器破坏，
;; 由这里保存/恢复。

(define (asm-clobber-registers i)
  (define h (make-hash))
  (for ([ins (in-list (i-asm-instrs i))])
    (match (asm-instr-datum ins)
      [(list 'fixed-reg _v preg)
       (define p (canonical-preg preg))
       (when (memq p slot-registers)
         (hash-set! h p #t))]
      [_ (void)]))
  h)

(define (asm-bound-out-slots i)
  (for/hash ([b (in-list (i-asm-bind i))]
             #:when (memq (cadr b) '(out inout)))
    (define source (caddr b))
    (values source #t)))

(define (clobbered-live-slots ins live regs)
  (cond
    [(or (i-call? ins) (i-call-ptr? ins))
     (define dst (if (i-call? ins) (i-call-dst ins) (i-call-ptr-dst ins)))
     (for/list ([s (in-hash-keys live)]
                #:when (and (hash-has-key? regs s) (not (equal? s dst))))
       s)]
    [(i-asm? ins)
     (define clobbers (asm-clobber-registers ins))
     (define exempt (asm-bound-out-slots ins))
     (for/list ([s (in-hash-keys live)]
                #:when (and (hash-has-key? regs s)
                            (not (hash-has-key? exempt s))
                            (hash-has-key? clobbers (hash-ref regs s))))
       s)]
    [else '()]))

(define (insert-clobber-spills c live-in live-out candidates regs)
  (for/list ([b (in-list (bir-code-blocks c))])
    (define instrs (bir-block-instrs b))
    (define n (length instrs))
    (define before (make-vector n '()))
    (define after (make-vector n '()))
    (define-values (tu _td) (term-use-def (bir-block-term b) candidates))
    (define live (hash-union (hash-ref live-out (bir-block-label b)) tu))
    (for ([i (in-range (sub1 n) -1 -1)])
      (define ins (list-ref instrs i))
      (define keep
        (sort (clobbered-live-slots ins live regs)
              string<? #:key slot-order-key))
      (unless (null? keep)
        (vector-set! before i (for/list ([s (in-list keep)]) (i-spill s (derived-source (i-src ins)))))
        (vector-set! after i (for/list ([s (in-list keep)]) (i-reload s (derived-source (i-src ins))))))
      (define-values (u d) (instr-use-def candidates ins))
      (set! live (hash-union u (hash-minus live d))))
    (define out '())
    (for ([i (in-list instrs)] [idx (in-naturals)])
      (set! out (append out (vector-ref before idx) (list i) (vector-ref after idx))))
    (struct-copy bir-block b [instrs out])))
