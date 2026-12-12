#lang racket/base

;; 把 BIR 里的 raw i-asm 变成“已校验、已分配寄存器、已 native 化”的 asm block。
;;
;; 有两条路径：
;;   - 统一分配（driver 使用）：prepare.rkt 先校验并准备 checked/liveness；
;;     regalloc/slot.rkt 把 asm vreg 与 BIR 槽放进同一个 machine 分配图；
;;     本文件的 finish-asm-regions 只消费 asm-colors 做 native 化。
;;   - 兼容路径（旧测试/单独调用）：lower-asm-regions 自己按 region 做
;;     liveness + 着色。两种路径下 vreg 身份仍只在当前 asm 表达式内。
;;
;; vreg 只在当前 asm 块内存在；跨块值必须走 rt 槽。

(provide lower-asm-regions
         finish-asm-regions
         i-asm->region)

(require racket/list
         racket/match
         "../common/api.rkt"
         "../core/api.rkt"
         "../liveness/api.rkt"
         "../regalloc/api.rkt"
         "region-model.rkt"
         "prepare.rkt"
         "elaborate.rkt")

(define (errorf fmt . args) (apply error 'asm-region-lower fmt args))

;; 统一分配（B 方案）后的收尾：颜色已经在 bir-code.asm-colors 中，
;; 这里只做 vreg -> preg 替换、frame spill 插入和 native 化。
(define (finish-asm-regions m prep #:native native-fn
                            #:spill-load [spill-load #f]
                            #:spill-store [spill-store #f]
                            #:normalize-preg [normalize values])
  (struct-copy bir-module m
               [codes (for/list ([c (in-list (bir-module-codes m))])
                        (finish-code c prep
                                     #:native native-fn
                                     #:spill-load spill-load
                                     #:spill-store spill-store))]))

(define (finish-code c prep #:native native-fn
                     #:spill-load spill-load #:spill-store spill-store)
  (define layout (bir-code-layout c))
  (define colors-table (bir-code-asm-colors c))
  ;; 有 spilled asm vreg 时，重建 machine 位置/liveness，用于：
  ;;   - 每条 raw 指令处哪些寄存器被 colored 值占用（free set）；
  ;;   - 每个 spilled vreg 的 region live-out（何时可以释放 scratch）。
  (define has-spill?
    (for*/or ([h (in-hash-values (or colors-table (hash)))]
              [v (in-hash-values h)])
      (slot? v)))
  (define plan
    (and has-spill?
         (let* ([checked (asm-preparation-checked prep)]
                [m (linearize-code c #:asm-checked checked)]
                [lv (machine-liveness m)]
                [pos-of (make-hasheq)])
           (for ([mi (in-vector (mfunc-positions m))])
             (define d (minstr-datum mi))
             (when (ar-instr? d) (hash-set! pos-of d (minstr-pos mi))))
           (list lv pos-of))))
  ;; instr-homes 以指令对象为 key；i-asm 会被替换成新的对象，
  ;; 这里把 home 表复制并同步到新 i-asm 上。
  (define old-homes (bir-code-instr-homes c))
  (define homes
    (and old-homes
         (let ([h (make-hasheq)])
           (for ([(k v) (in-hash old-homes)]) (hash-set! h k v))
           h)))
  (struct-copy bir-code c
               [instr-homes homes]
               [asm-colors #f]
               [blocks
                (for/list ([b (in-list (bir-code-blocks c))])
                  (struct-copy bir-block b
                               [instrs
                                (append*
                                 (for/list ([i (in-list (bir-block-instrs b))])
                                   (if (and (i-asm? i) colors-table)
                                       (let-values ([(i* pre post)
                                                     (finish-instr c i layout prep colors-table plan
                                                                   #:native native-fn
                                                                   #:spill-load spill-load
                                                                   #:spill-store spill-store)])
                                         (when (and homes (i-asm? i*))
                                           (define h (hash-ref old-homes i #f))
                                           (when h (hash-set! homes i* h)))
                                         (append pre (list i*) post))
                                       (list i))))]))]))

(define (slot-sort slots)
  (sort (remove-duplicates slots)
        string<?
        #:key (lambda (s) (format "~a:~a" (slot-off s) (or (slot-name s) "")))))

(define (finish-instr c i layout prep colors-table plan
                      #:native native-fn #:spill-load spill-load
                      #:spill-store spill-store)
  (define cr (hash-ref (asm-preparation-checked prep) i))
  (define colors (hash-ref colors-table i
                           (lambda ()
                             (errorf "asm has no unified allocation: ~a" (i-asm-src i)))))
  ;; 只有拿到物理寄存器的 bind 才进入 i-asm-bind；spill 的 bind 由
  ;; 下面的逐指令 wrapper / 边界 i-spill、i-reload 处理。
  (define bind*
    (for/list ([b (in-list (ar-checked-region-binds cr))]
               #:when (symbol? (hash-ref colors (ar-bind-name b) #f)))
      (define name (ar-bind-name b))
      (define preg (hash-ref colors name))
      (define source (ar-bind-source b))
      (define slot
        (cond [(not source) #f]
              [(slot? source) source]
              [else (or (layout-slot layout source)
                        (errorf "asm bind key has no slot: ~a" (key-name source)))]))
      (list preg (ar-bind-mode b) slot (ar-bind-type b))))
  ;; bind 的 spill 直接用源槽作为 spill home。若该槽在 asm 点仍有
  ;; register home，先把 home 写回帧槽（in/inout），asm 后再从帧槽
  ;; reload（out/inout；in 被实际写入时也算 out）。
  (define written-names
    (for*/hash ([ins (in-list (ar-checked-region-instrs cr))]
                [x (in-list (ar-instr-writes ins))])
      (values x #t)))
  (define pre-slots '())
  (define post-slots '())
  (for ([b (in-list (ar-checked-region-binds cr))])
    (define name (ar-bind-name b))
    (define target (hash-ref colors name #f))
    (when (slot? target)
      (define source (ar-bind-source b))
      (when (and (slot? source) (bir-code-home-at c i source))
        (when (memq (ar-bind-mode b) '(in inout))
          (set! pre-slots (cons source pre-slots)))
        (when (or (memq (ar-bind-mode b) '(out inout))
                  (hash-has-key? written-names name))
          (set! post-slots (cons source post-slots))))))
  (define spill-src (derived-source (i-asm-src i)))
  (define pre (for/list ([s (in-list (slot-sort pre-slots))])
                (i-spill s spill-src)))
  (define post (for/list ([s (in-list (slot-sort post-slots))])
                 (i-reload s spill-src)))
  ;; spilled vreg 使用局部 cache：第一次读时 load 到 scratch，写后标脏，
  ;; 只在 live range 结束 / scratch 压力 / 换出时 store。
  (define spill-targets
    (for/fold ([h (make-hash)])
              ([b (in-list (ar-checked-region-binds cr))])
      (define name (ar-bind-name b))
      (define target (hash-ref colors name #f))
      (when (slot? target) (hash-set! h name target))
      h))
  (define instrs
    (cond
      [(zero? (hash-count spill-targets))
       (simple-asm-instrs cr colors native-fn)]
      [else
       (define lv-region (hash-ref (asm-preparation-liveness prep) i))
       (spill-plan-instrs c i cr colors spill-targets plan lv-region
                          #:native native-fn
                          #:spill-load spill-load
                          #:spill-store spill-store)]))
  (values (i-asm bind* (i-asm-effects i) instrs (i-asm-src i))
          pre post))

(define (simple-asm-instrs cr colors native-fn)
  (define base-colors
    (for/hash ([(name c) (in-hash colors)] #:when (symbol? c))
      (values name c)))
  (append*
   (for/list ([ins (in-list (ar-checked-region-instrs cr))])
     (define src (ar-instr-src ins))
     (for/list ([native (in-list (native-fn
                                  (rewrite-vregs (ar-instr-datum ins) base-colors)))])
       (asm-instr native src)))))

(define asm-spill-available
  (remove-duplicates
   (append slot-home-registers
           asm-region-registers
           asm-spill-scratch-registers)))

;; 当前 raw 指令处可安全用作 spill scratch 的寄存器：
;; 不属于 colored live value、fixed vreg、固定角色或该指令的物理 clobber。
(define (asm-free-regs c i ins colors cr lv pos-of)
  (define pos (hash-ref pos-of ins))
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
    (hash-set! occupied (ar-fixed-preg f) #t))
  ;; 即使是 dead destination，native 指令仍会写它的物理寄存器，
  ;; 不能让 scratch 持有需要跨该指令的值。
  (for ([x (in-list (ar-instr-writes ins))])
    (cond
      [(hash-has-key? bind-names x)
       (define c0 (hash-ref colors x #f))
       (when (symbol? c0) (hash-set! occupied c0 #t))]
      [else (hash-set! occupied (canonical-preg x) #t)]))
  (for/list ([r (in-list asm-spill-available)]
             #:unless (hash-has-key? occupied r))
    r))

(define (spill-plan-instrs c i cr colors spill-targets plan lv-region
                           #:native native-fn
                           #:spill-load spill-load
                           #:spill-store spill-store)
  (unless (and spill-load spill-store)
    (errorf "asm vreg spill needs backend load/store callbacks: ~a"
            (i-asm-src i)))
  (define lv (car plan))
  (define pos-of (cadr plan))
  (define instrs (ar-checked-region-instrs cr))
  (define live-out-vec (ar-liveness-live-out lv-region))
  (define free-regs
    (for/list ([ins (in-list instrs)])
      (asm-free-regs c i ins colors cr lv pos-of)))
  (define base-colors
    (for/hash ([(name col) (in-hash colors)] #:when (symbol? col))
      (values name col)))
  ;; next-use 用于 eviction 选择：优先换出下一次使用最远的 vreg。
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
  (define held (make-hash))       ; vreg name -> scratch preg
  (define dirty (make-hash))      ; vreg name -> #t
  (define out '())
  (define (emit! native src)
    (set! out (append out (list (asm-instr native src)))))
  (define (store-name! name src)
    (define r (hash-ref held name))
    (when (and (hash-ref dirty name #f) (eq? r 'x31))
      (errorf "asm spill: dirty value in x31 cannot be stored: ~a"
              (i-asm-src i)))
    (define native
      (if (hash-ref dirty name #f)
          (spill-store (hash-ref spill-targets name) r)
          '()))
    (hash-remove! held name)
    (hash-remove! dirty name)
    native)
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
       (define-values (victim ins) (evict-one! protect idx src))
       (cond
         [victim
          (define avail (available-at free store-safe?))
          (unless (pair? avail)
            (errorf "asm spill: eviction did not free a scratch at ~a"
                    (i-asm-src i)))
          (values (car avail) ins)]
         [else
          (errorf "asm spill: no free register for ~a"
                  (i-asm-src i))])]))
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
        (for ([native (in-list (store-name! name src))])
          (emit! native src))))
    (define spilled-reads
      (for/list ([x (in-list reads)] #:when (hash-has-key? spill-targets x)) x))
    (define spilled-writes
      (for/list ([x (in-list writes)] #:when (hash-has-key? spill-targets x)) x))
    (define write-set
      (for/hash ([x (in-list spilled-writes)]) (values x #t)))
    ;; 之前只读、现在被写的 vreg 若恰在 x31，先搬到 store-safe scratch。
    (for ([name (in-list (hash-keys held))])
      (when (and (eq? (hash-ref held name) 'x31)
                 (hash-has-key? write-set name))
        (for ([native (in-list (store-name! name src))]) (emit! native src))))
    ;; 读：不在 scratch 的先 load。
    (for ([name (in-list spilled-reads)])
      (unless (hash-has-key? held name)
        (define-values (r evict-ins)
          (alloc-scratch! free protect idx src (hash-has-key? write-set name)))
        (for ([native (in-list evict-ins)]) (emit! native src))
        (for ([native (in-list (spill-load r (hash-ref spill-targets name)))])
          (emit! native src))
        (hash-set! held name r)
        (hash-set! dirty name #f)))
    ;; 只写不读：也要分配 store-safe scratch；不需要 load。
    (for ([name (in-list spilled-writes)])
      (unless (hash-has-key? held name)
        (define-values (r evict-ins) (alloc-scratch! free protect idx src #t))
        (for ([native (in-list evict-ins)]) (emit! native src))
        (hash-set! held name r)
        (hash-set! dirty name #f)))
    (define rewrite-map
      (for/fold ([h (hash-copy base-colors)]) ([(name r) (in-hash held)])
        (hash-set! h name r)
        h))
    (for ([native (in-list (native-fn
                            (rewrite-vregs (ar-instr-datum ins) rewrite-map)))])
      (emit! native src))
    (for ([name (in-list spilled-writes)])
      (when (hash-has-key? held name)
        (hash-set! dirty name #t)))
    ;; live range 结束的 held 直接 store 并释放。
    (define live-out (vector-ref live-out-vec idx))
    (for ([name (in-list (hash-keys held))])
      (unless (hash-has-key? live-out name)
        (for ([native (in-list (store-name! name src))])
          (emit! native src)))))
  ;; region 末尾把仍 dirty 的 held 写回。
  (define end-src (i-asm-src i))
  (for ([name (in-list (sort (hash-keys held) symbol<?))])
    (when (hash-ref dirty name #f)
      (for ([native (in-list (spill-store (hash-ref spill-targets name)
                                          (hash-ref held name)))])
        (emit! native end-src))))
  out)

(define (lower-asm-regions m #:effects effect-fn #:native native-fn
                          #:physical-register? physical-register?
                          #:spill-load [spill-load #f]
                          #:spill-store [spill-store #f]
                          #:normalize-preg [normalize values])
  (define unified?
    (for/or ([c (in-list (bir-module-codes m))])
      (and (bir-code-asm-colors c) #t)))
  (cond
    [unified?
     (define prep (prepare-asm-regions m
                                       #:effects effect-fn
                                       #:physical-register? physical-register?
                                       #:normalize-preg normalize))
     (finish-asm-regions m prep #:native native-fn
                         #:spill-load spill-load
                         #:spill-store spill-store
                         #:normalize-preg normalize)]
    [else
     (struct-copy bir-module m
                  [codes (for/list ([c (in-list (bir-module-codes m))])
                           (elaborate-code c #:effects effect-fn #:native native-fn
                                           #:physical-register? physical-register?
                                           #:normalize-preg normalize))])]))

(define (elaborate-code c #:effects effect-fn #:native native-fn
                          #:physical-register? physical-register?
                          #:normalize-preg normalize)
  (define c* (coalesce-asm-regs c #:normalize-preg normalize))
  (define layout (bir-code-layout c*))
  ;; instr-homes 以指令对象为 key；i-asm 会被替换成新的对象，
  ;; 这里把 home 表复制并同步到新 i-asm 上。
  (define old-homes (bir-code-instr-homes c*))
  (define homes
    (and old-homes
         (let ([h (make-hasheq)])
           (for ([(k v) (in-hash old-homes)]) (hash-set! h k v))
           h)))
  (struct-copy bir-code c*
               [instr-homes homes]
               [blocks
                (for/list ([b (in-list (bir-code-blocks c*))])
                  (struct-copy bir-block b
                               [instrs
                                (for/list ([i (in-list (bir-block-instrs b))]
                                           [idx (in-naturals)])
                                  (define i*
                                    (elaborate-instr i layout
                                                     #:region-id (list (bir-block-label b) idx)
                                                     #:effects effect-fn
                                                     #:native native-fn
                                                     #:physical-register? physical-register?
                                                     #:normalize-preg normalize))
                                  (when (and homes (i-asm? i) (i-asm? i*))
                                    (define h (hash-ref old-homes i #f))
                                    (when h (hash-set! homes i* h)))
                                  i*)]))]))

;; ---------------------------------------------------------------------------
;; coalesce：out/inout 的 BIR home 变成 region 级 fixed

(define (coalesce-asm-regs c #:normalize-preg normalize)
  (define slot-regs (bir-code-regs c))
  (cond
    [(not slot-regs) c]
    [else
     ;; coalesce 会替换 i-asm 对象；同步复制 instr-homes。
     (define old-homes (bir-code-instr-homes c))
     (define homes
       (and old-homes
            (let ([h (make-hasheq)])
              (for ([(k v) (in-hash old-homes)]) (hash-set! h k v))
              h)))
     (struct-copy bir-code c
                  [instr-homes homes]
                  [blocks
                   (for/list ([b (in-list (bir-code-blocks c))])
                     (struct-copy bir-block b
                                  [instrs
                                   (for/list ([i (in-list (bir-block-instrs b))])
                                     (define i* (coalesce-instr c i normalize))
                                     (when (and homes (i-asm? i) (i-asm? i*))
                                       (define h (hash-ref old-homes i #f))
                                       (when h (hash-set! homes i* h)))
                                     i*)]))])]))

(define (fixed-reg-names instrs)
  (for/fold ([h (make-hash)]) ([ins (in-list instrs)])
    (match (asm-instr-datum ins)
      [(list 'fixed-reg v _preg) (hash-set! h v #t) h]
      [_ h])))

(define (coalesce-instr c i normalize)
  (cond
    [(not (i-asm? i)) i]
    [else
     (define instrs (i-asm-instrs i))
     (define existing (fixed-reg-names instrs))
     (define used-pregs
       (for/fold ([h (make-hash)]) ([ins (in-list instrs)])
         (match (asm-instr-datum ins)
           [(list 'fixed-reg _v preg) (hash-set! h (normalize preg) #t) h]
           [_ h])))
     (define adds
       (for/list ([bind (in-list (i-asm-bind i))])
         (match-define (list v mode source _type) bind)
         ;; 只有该 asm 指令处 home 仍生效时才 coalesce；局部 spill 的
         ;; memory interval 必须保留边界 load/store。
         (define preg (and (memq mode '(out inout))
                           (slot? source)
                           (bir-code-home-at c i source)))
         (and preg
              (not (hash-has-key? existing v))
              (not (hash-has-key? used-pregs preg))
              (begin (hash-set! used-pregs preg #t)
                     (asm-instr (list 'fixed-reg v preg)
                                (derived-source (i-asm-src i)))))))
     (define adds* (filter values adds))
     (if (null? adds*)
         i
         (struct-copy i-asm i [instrs (append adds* instrs)]))]))

;; ---------------------------------------------------------------------------
;; 一个 i-asm = 一个独立 region

(define (elaborate-instr i layout
                         #:region-id region-id
                         #:effects effect-fn
                         #:native native-fn
                         #:physical-register? physical-register?
                         #:normalize-preg normalize)
  (cond
    [(not (i-asm? i)) i]
    [else
     (define region (i-asm->region region-id i))
     (define allocation
       (elaborate-region region
                         #:effects effect-fn
                         #:physical-register? physical-register?
                         #:normalize-preg normalize))
     (define colors (ar-allocation-colors allocation))
     (define bind*
       (for/list ([b (in-list (ar-allocation-binds allocation))])
         (define name (ar-bind-name b))
         (define preg (hash-ref colors name
                                (lambda () (errorf "unallocated vreg ~a" name))))
         (define source (ar-bind-source b))
         (define slot
           (cond [(not source) #f]
                 [(slot? source) source]
                 [else (or (layout-slot layout source)
                           (errorf "asm bind key has no slot: ~a" (key-name source)))]))
         (list preg (ar-bind-mode b) slot (ar-bind-type b))))
     (define instrs
       (append*
        (for/list ([ins (in-list (ar-allocation-instrs allocation))])
          (define src (ar-instr-src ins))
          (for/list ([native (in-list (native-fn (rewrite-vregs (ar-instr-datum ins) colors)))])
            (asm-instr native src)))))
     (i-asm bind* (i-asm-effects i) instrs (i-asm-src i))]))

(define (rewrite-vregs x colors)
  (cond
    [(symbol? x) (hash-ref colors x x)]
    [(list? x) (map (lambda (e) (rewrite-vregs e colors)) x)]
    [else x]))
