#lang racket/base

;; asm vreg frame spill 的局部计划。
;;
;; 输入是已经完成统一着色的结果：
;;   - spilled vreg -> spill slot
;;   - colored vreg -> preg
;; 以及 machine liveness/positions。
;;
;; 输出是纯数据 plan item：
;;   load scratch, spill-slot
;;   instr ar-instr, rewrite-map
;;   store scratch, spill-slot
;;
;; 这里不做 native 展开，也不访问 backend；asm-region/materialize 消费 plan。

(provide (struct-out asm-plan-load)
         (struct-out asm-plan-store)
         (struct-out asm-plan-instr)
         build-asm-spill-plan)

(struct asm-plan-load (scratch slot src) #:transparent)
(struct asm-plan-store (scratch slot src) #:transparent)
(struct asm-plan-instr (ai rewrite-map) #:transparent)

(require racket/list
         "../common/api.rkt"
         "../core/api.rkt"
         "../liveness/machine-view.rkt"
         "../asm-region/region-model.rkt")

(define asm-spill-available
  (remove-duplicates
   (append slot-home-registers
           asm-region-registers
           asm-spill-scratch-registers)))

;; 当前 raw 指令处可安全用作 spill scratch 的寄存器。
(define (asm-free-regs c i ins colors cr m lv pos-of)
  (define pos (hash-ref pos-of ins))
  (define mi (vector-ref (mfunc-positions m) pos))
  (define live (hash-union (vector-ref (mliveness-live-before lv) pos)
                           (vector-ref (mliveness-live-after lv) pos)))
  (define occupied (make-hash))
  (define bind-names
    (for/hash ([b (in-list (ar-checked-region-binds cr))])
      (values (ar-bind-name b) #t)))
  (for ([k (in-hash-keys live)])
    (cond
      [(asm-vreg? k)
       (define c0 (hash-ref colors (asm-vreg-name k) #f))
       (when (symbol? c0) (hash-set! occupied c0 #t))]
      [(slot? k)
       (define home (bir-code-home-at c i k))
       (when home (hash-set! occupied home #t))]))
  (for ([f (in-list (ar-checked-region-fixed cr))])
    (hash-set! occupied (canonical-preg (ar-fixed-preg f)) #t))
  ;; 即使是 dead destination，native 指令仍会写它的物理寄存器。
  (for ([x (in-list (ar-instr-writes ins))])
    (cond
      [(hash-has-key? bind-names x)
       (define c0 (hash-ref colors x #f))
       (when (symbol? c0) (hash-set! occupied c0 #t))]
      [else (hash-set! occupied (canonical-preg x) #t)]))
  (for/list ([r (in-list asm-spill-available)]
             #:unless (hash-has-key? occupied r))
    r))

(define (build-asm-spill-plan c i cr colors spill-targets m lv pos-of)
  (define instrs (ar-checked-region-instrs cr))
  (define free-regs
    (for/list ([ins (in-list instrs)])
      (asm-free-regs c i ins colors cr m lv pos-of)))
  (define base-colors
    (for/hash ([(name col) (in-hash colors)] #:when (symbol? col))
      (values name col)))
  (define (live-out-names ins)
    (define pos (hash-ref pos-of ins))
    (for/hash ([k (in-hash-keys (vector-ref (mliveness-live-after lv) pos))]
               #:when (asm-vreg? k))
      (values (asm-vreg-name k) #t)))
  ;; next-use 用于 eviction 选择。
  (define next-use (make-hash))
  (for ([ins (in-list instrs)] [idx (in-naturals)])
    (for ([x (in-list (remove-duplicates
                       (append (ar-instr-reads ins) (ar-instr-writes ins))))]
          #:when (hash-has-key? spill-targets x))
      (hash-update! next-use x
                    (lambda (xs) (append xs (list idx)))
                    '())))
  (define (next-use-after name idx)
    (or (for/first ([u (in-list (hash-ref next-use name '()))]
                    #:when (> u idx))
          u)
        1000000))
  (define held (make-hash))
  (define dirty (make-hash))
  (define out '())
  (define (emit! item) (set! out (append out (list item))))
  (define (store-name! name src)
    (define r (hash-ref held name))
    (define items
      (if (hash-ref dirty name #f)
          (list (asm-plan-store r (hash-ref spill-targets name) src))
          '()))
    (hash-remove! held name)
    (hash-remove! dirty name)
    items)
  (define (held-regs)
    (for/list ([(name r) (in-hash held)]) r))
  (define (available-at free store-safe?)
    (for/list ([r (in-list free)]
               #:unless (or (memq r (held-regs))
                            (and store-safe? (eq? r 'x31))))
      r))
  (define (evict-one! protect idx src)
    (define candidates
      (for/list ([(name r) (in-hash held)]
                 #:unless (hash-has-key? protect name))
        name))
    (cond
      [(null? candidates) (values #f '())]
      [else
       (define victim
         (car (sort candidates
                    (lambda (a b)
                      (define na (next-use-after a idx))
                      (define nb (next-use-after b idx))
                      (if (= na nb)
                          (string<? (symbol->string a) (symbol->string b))
                          (> na nb))))))
       (values victim (store-name! victim src))]))
  (define (alloc-scratch! free protect idx src store-safe?)
    (cond
      [(pair? (available-at free store-safe?))
       (values (car (available-at free store-safe?)) '())]
      [else
       (define-values (victim items) (evict-one! protect idx src))
       (cond
         [victim
          (define avail (available-at free store-safe?))
          (unless (pair? avail)
            (error 'asm-spill-plan "eviction did not free a scratch"))
          (values (car avail) items)]
         [else (error 'asm-spill-plan "no free register for spilled asm vreg")])]))
  (for ([ins (in-list instrs)]
        [idx (in-naturals)]
        [free (in-list free-regs)])
    (define src (ar-instr-src ins))
    (define reads (remove-duplicates (ar-instr-reads ins)))
    (define writes (remove-duplicates (ar-instr-writes ins)))
    (define protect
      (for/hash ([x (in-list (append reads writes))]) (values x #t)))
    ;; 当前指令不 free 的 held scratch 先换出。
    (for ([name (in-list (hash-keys held))])
      (define r (hash-ref held name))
      (unless (memq r free)
        (for ([item (in-list (store-name! name src))]) (emit! item))))
    (define spilled-reads
      (for/list ([x (in-list reads)] #:when (hash-has-key? spill-targets x)) x))
    (define spilled-writes
      (for/list ([x (in-list writes)] #:when (hash-has-key? spill-targets x)) x))
    (define write-set
      (for/hash ([x (in-list spilled-writes)]) (values x #t)))
    ;; 之前只读、现在被写的 vreg 若在 x31，先搬走。
    (for ([name (in-list (hash-keys held))])
      (when (and (eq? (hash-ref held name) 'x31)
                 (hash-has-key? write-set name))
        (for ([item (in-list (store-name! name src))]) (emit! item))))
    ;; 读：不在 scratch 的先 load。
    (for ([name (in-list spilled-reads)])
      (unless (hash-has-key? held name)
        (define-values (r evict-items)
          (alloc-scratch! free protect idx src (hash-has-key? write-set name)))
        (for ([item (in-list evict-items)]) (emit! item))
        (emit! (asm-plan-load r (hash-ref spill-targets name) src))
        (hash-set! held name r)
        (hash-set! dirty name #f)))
    ;; 只写不读：也要分配 store-safe scratch；不需要 load。
    (for ([name (in-list spilled-writes)])
      (unless (hash-has-key? held name)
        (define-values (r evict-items)
          (alloc-scratch! free protect idx src #t))
        (for ([item (in-list evict-items)]) (emit! item))
        (hash-set! held name r)
        (hash-set! dirty name #f)))
    (define rewrite-map
      (for/fold ([h (hash-copy base-colors)]) ([(name r) (in-hash held)])
        (hash-set! h name r)
        h))
    (emit! (asm-plan-instr ins rewrite-map))
    (for ([name (in-list spilled-writes)])
      (when (hash-has-key? held name)
        (hash-set! dirty name #t)))
    ;; live range 结束的 held 直接 store 并释放。
    (define live-out (live-out-names ins))
    (for ([name (in-list (hash-keys held))])
      (unless (hash-has-key? live-out name)
        (for ([item (in-list (store-name! name src))]) (emit! item)))))
  ;; region 末尾把仍 dirty 的 held 写回。
  (define end-src (i-asm-src i))
  (for ([name (in-list (sort (hash-keys held) symbol<?))])
    (when (hash-ref dirty name #f)
      (emit! (asm-plan-store (hash-ref held name)
                             (hash-ref spill-targets name)
                             end-src))))
  out)
