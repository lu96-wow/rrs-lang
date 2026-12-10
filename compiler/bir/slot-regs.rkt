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
         "./bir-cfg.rkt")

(define (errorf fmt . args) (apply error 'bir-slot-regs fmt args))

;; 常规 BIR 发射不用的寄存器。s2-s6（x18-x22）留给 asm 的跨 asm temp。
(define slot-registers '(x8 x9 x11 x12 x13 x14 x15 x16 x17 x29 x30))

;; ABI 名 -> xN，用于识别 asm 里直接写出的物理寄存器。
(define preg-alias
  (hash 's0 'x8 's1 'x9
        'a1 'x11 'a2 'x12 'a3 'x13 'a4 'x14 'a5 'x15 'a6 'x16 'a7 'x17
        't4 'x29 't5 'x30))

(define (canonical-preg p) (hash-ref preg-alias p p))

(define (assign-slot-registers m)
  (struct-copy bir-module m
               [codes (for/list ([c (in-list (bir-module-codes m))])
                        (assign-code c))]))

(define (assign-code c)
  (define layout (bir-code-layout c))
  (define addr-taken (address-taken-slots c))
  (define blocked (asm-blocked-registers c))
  (define available (filter (lambda (p) (not (hash-has-key? blocked p))) slot-registers))
  (define candidates (candidate-slots c layout addr-taken))
  (cond
    [(or (zero? (hash-count candidates)) (null? available)) c]
    [else
     (define blocks (bir-code-blocks c))
     (define live-in (make-hash))
     (define live-out (make-hash))
     (for ([b (in-list blocks)])
       (hash-set! live-in (bir-block-label b) (make-hash))
       (hash-set! live-out (bir-block-label b) (make-hash)))
     (define (succ-live b)
       (for/fold ([h (make-hash)])
                 ([s (in-list (bir-successors c b))])
         (hash-union! h (hash-ref live-in s (make-hash)))))
     (define (solve-liveness!)
       (define changed? #f)
       (for ([b (in-list blocks)])
         (define id (bir-block-label b))
         (define out (succ-live b))
         (define in0 (block-live-in b out candidates))
         (unless (and (equal? out (hash-ref live-out id))
                      (equal? in0 (hash-ref live-in id)))
           (set! changed? #t)
           (hash-set! live-out id out)
           (hash-set! live-in id in0)))
       changed?)
     (let loop () (when (solve-liveness!) (loop)))
     (define g (interference-graph c live-in live-out candidates))
     (define regs (color-candidates candidates g available))
     (cond
       [(zero? (hash-count regs)) c]
       [else
        (struct-copy bir-code c
                     [blocks (insert-call-spills c live-in live-out candidates regs)]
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

(define (candidate-slots c layout addr-taken)
  (for/fold ([h (make-hash)])
            ([s (in-hash-values (frame-layout-slot-map layout))])
    (when (and (eq? (slot-region s) 'raw)
               (not (hash-has-key? addr-taken s))
               (= (or (slot-size s) 0) 8))
      (hash-set! h s #t))
    h))

;; asm 里直接出现的物理寄存器 / fixed-reg 目标，如果是 home 候选，则不能用作 home。
(define (asm-blocked-registers c)
  (define blocked (make-hash))
  (for* ([b (in-list (bir-code-blocks c))]
         [i (in-list (bir-block-instrs b))]
         #:when (i-asm? i))
    (define vregs
      (for/hash ([bind (in-list (i-asm-bind i))]) (values (car bind) #t)))
    (for ([ins (in-list (i-asm-instrs i))])
      (match ins
        [(list 'fixed-reg _v preg)
         (define p (canonical-preg preg))
         (when (memq p slot-registers) (hash-set! blocked p #t))]
        [_ (void)])
      (for ([x (in-list (flatten ins))])
        (define p (and (symbol? x) (canonical-preg x)))
        (when (and p
                   (memq p slot-registers)
                   (not (hash-has-key? vregs x)))
          (hash-set! blocked p #t)))))
  blocked)

;; ---------------------------------------------------------------------------
;; liveness

(define (hash-copy* h)
  (for/fold ([m (make-hash)]) ([(k v) (in-hash h)]) (hash-set! m k v) m))

(define (hash-union! a b)
  (for ([(k v) (in-hash b)]) (hash-set! a k v))
  a)

(define (hash-union a b) (hash-union! (hash-copy* a) b))

(define (hash-minus a b)
  (for/hash ([(k v) (in-hash a)] #:unless (hash-has-key? b k)) (values k v)))

(define (candidate? candidates x)
  (and (slot? x) (hash-has-key? candidates x)))

(define (hash-keep-keys h keep)
  (for/hash ([(k v) (in-hash h)] #:when (hash-has-key? keep k)) (values k v)))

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
  (define (uses . xs) (candidate-set candidates xs))
  (match i
    [(? i-const?) (values (make-hash) (one-def (i-const-dst i)))]
    [(? i-mov?) (values (uses (i-mov-src i)) (one-def (i-mov-dst i)))]
    [(? i-binop?) (values (uses (i-binop-a i) (i-binop-b i)) (one-def (i-binop-dst i)))]
    [(? i-cmp?) (values (uses (i-cmp-a i) (i-cmp-b i)) (one-def (i-cmp-dst i)))]
    [(? i-load?) (values (uses (i-load-addr i) (i-load-off i)) (one-def (i-load-dst i)))]
    [(? i-store?) (values (uses (i-store-addr i) (i-store-off i) (i-store-src i)) (make-hash))]
    [(? i-addrof?) (values (make-hash) (one-def (i-addrof-dst i)))]
    [(? i-addr?) (values (uses (i-addr-base i) (i-addr-off i)) (one-def (i-addr-dst i)))]
    [(? i-label?) (values (make-hash) (make-hash))]
    [(? i-jump?) (values (make-hash) (make-hash))]
    [(? i-brz?) (values (uses (i-brz-a i)) (make-hash))]
    [(? i-brnz?) (values (uses (i-brnz-a i)) (make-hash))]
    [(? i-call?) (values (candidate-set candidates (i-call-rands i))
                         (if (i-call-dst i) (one-def (i-call-dst i)) (make-hash)))]
    [(? i-tailcall?) (values (candidate-set candidates (i-tailcall-rands i)) (make-hash))]
    [(? i-ret?) (values (if (i-ret-value i) (uses (i-ret-value i)) (make-hash)) (make-hash))]
    [(? i-alloc?) (values (uses (i-alloc-size i)) (one-def (i-alloc-dst i)))]
    [(? i-global-get?) (values (make-hash) (one-def (i-global-get-dst i)))]
    [(? i-global-set?) (values (uses (i-global-set-src i)) (make-hash))]
    [(? i-trap?) (values (uses (i-trap-code i)) (make-hash))]
    [(? i-spill?) (values (make-hash) (make-hash))]
    [(? i-reload?) (values (make-hash) (make-hash))]
    [(? i-asm?)
     (define u (make-hash))
     (define d (make-hash))
     (for ([bind (in-list (i-asm-bind i))])
       (match-define (list _v mode source _type) bind)
       (when (candidate? candidates source)
         (when (memq mode '(in inout)) (hash-set! u source #t))
         (when (memq mode '(out inout)) (hash-set! d source #t))))
     (values u d)]
    [_ (values (make-hash) (make-hash))]))

(define (block-use-def b candidates)
  (for/fold ([u (make-hash)] [d (make-hash)])
            ([i (in-list (bir-block-instrs b))])
    (define-values (ui di) (instr-use-def candidates i))
    (values (hash-union! u ui) (hash-union! d di))))

(define (block-live-in b out candidates)
  (define-values (u d) (block-use-def b candidates))
  (hash-union u (hash-minus out d)))

;; ---------------------------------------------------------------------------
;; 干涉图

(define (add-edge! g a b)
  (unless (equal? a b)
    (hash-set! (hash-ref g a) b #t)
    (hash-set! (hash-ref g b) a #t)))

(define (interference-graph c live-in live-out candidates)
  (define g (for/hash ([s (in-hash-keys candidates)]) (values s (make-hash))))
  (for ([b (in-list (bir-code-blocks c))])
    (define live (hash-copy* (hash-ref live-out (bir-block-label b))))
    (for ([i (in-list (reverse (bir-block-instrs b)))])
      (define-values (u d) (instr-use-def candidates i))
      (define d* (hash-keep-keys d candidates))
      ;; 干涉：defs 与 live-out 重叠；uses 与 live-out 同时需要。
      (define interf (hash-union (hash-union u d*) live))
      (define names (hash-keys interf))
      (for* ([a (in-list names)] [b (in-list names)] #:unless (equal? a b))
        (add-edge! g a b))
      (set! live (hash-union u (hash-minus live d)))))
  g)

;; ---------------------------------------------------------------------------
;; 着色

(define (color-candidates candidates g available)
  (define colors (make-hash))
  (define (degree s) (hash-count (hash-ref g s (make-hash))))
  (define ordered
    (sort (hash-keys candidates)
          (lambda (a b)
            (define da (degree a))
            (define db (degree b))
            (if (= da db)
                (string<? (format "~a" a) (format "~a" b))
                (> da db)))))
  (for ([s (in-list ordered)])
    (define bad
      (for/hash ([n (in-hash-keys (hash-ref g s (make-hash)))]
                 #:when (hash-has-key? colors n))
        (values (hash-ref colors n) #t)))
    (define pick (findf (lambda (p) (not (hash-has-key? bad p))) available))
    (when pick (hash-set! colors s pick)))
  colors)

;; ---------------------------------------------------------------------------
;; call spill/reload

(define (insert-call-spills c live-in live-out candidates regs)
  (for/list ([b (in-list (bir-code-blocks c))])
    (define instrs (bir-block-instrs b))
    (define n (length instrs))
    (define before (make-vector n '()))
    (define after (make-vector n '()))
    (define live (hash-copy* (hash-ref live-out (bir-block-label b))))
    (for ([i (in-range (sub1 n) -1 -1)])
      (define ins (list-ref instrs i))
      (when (i-call? ins)
        (define dst (i-call-dst ins))
        (define keep
          (for/list ([s (in-hash-keys live)]
                     #:when (and (hash-has-key? regs s) (not (equal? s dst))))
            s))
        (vector-set! before i (for/list ([s (in-list keep)]) (i-spill s)))
        (vector-set! after i (for/list ([s (in-list keep)]) (i-reload s))))
      (define-values (u d) (instr-use-def candidates ins))
      (set! live (hash-union u (hash-minus live d))))
    (define out '())
    (for ([i (in-list instrs)] [idx (in-naturals)])
      (set! out (append out (vector-ref before idx) (list i) (vector-ref after idx))))
    (struct-copy bir-block b [instrs out])))
