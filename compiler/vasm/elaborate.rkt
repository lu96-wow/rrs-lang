#lang racket/base

;; 把 BIR 里的 raw i-asm 变成“已校验、已分配寄存器、已 native 化”的 asm block。
;;
;; 输入 raw i-asm: bind 是 (vreg mode key type)，instrs 是 vasm 表面指令。
;; 输出 i-asm:     bind 是 (preg mode slot type)，instrs 是 native 指令。
;;
;; 0011 §10.8：vreg 是函数级身份。同一个 vreg 名出现在多个 asm 块里，
;; 使用同一个物理寄存器；liveness/干涉图/fixed-reg 约束在函数级合并。
;;
;; 本轮允许 temp 在同一个 BIR 基本块内的多个 asm 块之间携带值：
;;   - 该块内不能有 call/tailcall；
;;   - 这些 temp 只能使用 cross-asm-registers（s2-s6），
;;     常规 vreg 不能使用这些寄存器。
;; temp 跨 BIR 块仍明确报错。

(provide elaborate-vasm)

(require racket/list
         racket/match
         "../bir/api.rkt"
         "model.rkt"
         "validate.rkt"
         "analysis.rkt"
         "regalloc.rkt")

(define (errorf fmt . args) (apply error 'vasm-elaborate fmt args))

;; 一个 asm 块从原始 i-asm 到校验后的 vblock 的显式状态。
;; vblock 为 #f 表示尚未校验。
(struct asm-entry (block raw vblock) #:transparent)

(define (elaborate-vasm m #:effects effect-fn #:native native-fn
                          #:physical-register? physical-register?
                          #:normalize-preg [normalize values])
  (struct-copy bir-module m
               [codes (for/list ([c (in-list (bir-module-codes m))])
                        (elaborate-code c #:effects effect-fn #:native native-fn
                                        #:physical-register? physical-register?
                                        #:normalize-preg normalize))]))

(define (elaborate-code c #:effects effect-fn #:native native-fn
                          #:physical-register? physical-register?
                          #:normalize-preg normalize)
  (define c* (coalesce-asm-regs c))
  (define layout (bir-code-layout c*))
  (define raw-entries (collect-asm-entries c*))
  ;; 先确定跨 asm temp 的名字，再校验；它们在后续 asm 块入口视为已定义。
  (define cross (check-temp-scope! c* raw-entries))
  (define entries (validate-entries raw-entries cross effect-fn physical-register? normalize))
  (define vregs (merge-vregs entries))
  (define lvs
    (for/list ([e (in-list entries)])
      (block-liveness (asm-entry-vblock e) #:normalize-preg normalize)))
  (define lv (restrict-cross-registers! (merge-liveness lvs) vregs cross))
  (define colors (allocate-liveness vregs lv #:normalize-preg normalize))
  (define entry-by-raw
    (for/hasheq ([e (in-list entries)])
      (values (asm-entry-raw e) e)))
  (struct-copy bir-code c*
               [blocks (for/list ([b (in-list (bir-code-blocks c*))])
                         (elaborate-block b layout entry-by-raw colors
                                          #:native native-fn))]))

;; raw i-asm 按源码/块顺序收集；此时尚未校验。
(define (collect-asm-entries c)
  (for*/list ([b (in-list (bir-code-blocks c))]
              [i (in-list (bir-block-instrs b))]
              #:when (i-asm? i))
    (asm-entry (bir-block-label b) i #f)))

(define (validate-entries entries cross effect-fn physical-register? normalize)
  (define cross-names (hash-keys cross))
  (for/list ([e (in-list entries)])
    (define raw (asm-entry-raw e))
    (asm-entry (asm-entry-block e) raw
               (validate-asm-block (i-asm-bind raw) (i-asm-effects raw) (i-asm-instrs raw)
                                   #:effects effect-fn
                                   #:physical-register? physical-register?
                                   #:normalize-preg normalize
                                   #:initial-defined cross-names))))

;; BIR 槽分配给了 s0/s1：把对应的 asm vreg 固定到同一个寄存器，
;; 这样 emit-asm 可以省略边界 load/store。
(define (coalesce-asm-regs c)
  (define slot-regs (bir-code-regs c))
  (cond
    [(not slot-regs) c]
    [else
     (define vreg->preg (coalesced-vregs c slot-regs))
     (cond
       [(zero? (hash-count vreg->preg)) c]
       [else
        (struct-copy bir-code c
                     [blocks (for/list ([b (in-list (bir-code-blocks c))])
                               (struct-copy bir-block b
                                            [instrs (for/list ([i (in-list (bir-block-instrs b))])
                                                      (coalesce-instr i vreg->preg))]))])])]))

(define (coalesced-vregs c slot-regs)
  (define m (make-hash))
  (define explicit (make-hash))
  (for* ([b (in-list (bir-code-blocks c))]
         [i (in-list (bir-block-instrs b))]
         #:when (i-asm? i))
    (for ([bind (in-list (i-asm-bind i))])
      (match-define (list v mode source _type) bind)
      ;; `in` 只读：asm 可以写这个 vreg，但不能让它和 home 共用寄存器，
      ;; 否则会破坏 home 里保存的 rt 值。只有 out/inout 可以 coalesce。
      (define preg (and (memq mode '(out inout))
                        (slot? source)
                        (hash-ref slot-regs source #f)))
      (when preg
        (define old (hash-ref m v #f))
        (cond
          [(not old) (hash-set! m v preg)]
          [(not (equal? old preg)) (hash-set! m v 'conflict)])))
    (for ([v (in-hash-keys (fixed-reg-names (i-asm-instrs i)))])
      (hash-set! explicit v #t)))
  ;; 冲突的 vreg 不 coalesce；用户显式 fixed-reg 的 vreg 也不覆盖。
  (for ([v (in-hash-keys explicit)]) (hash-remove! m v))
  (for/hash ([(v p) (in-hash m)] #:unless (eq? p 'conflict))
    (values v p)))

(define (fixed-reg-names instrs)
  (for/fold ([h (make-hash)]) ([ins (in-list instrs)])
    (match ins
      [(list 'fixed-reg v _preg) (hash-set! h v #t) h]
      [_ h])))

(define (coalesce-instr i vreg->preg)
  (cond
    [(i-asm? i)
     (define existing (fixed-reg-names (i-asm-instrs i)))
     ;; 同一个 asm 块里同一个物理寄存器只固定一个 vreg；
     ;; 其余绑定退回边界 load/store，避免 validate 的 fixed-reg 冲突。
     (define used-pregs (make-hash))
     (define fixed
       (for/list ([bind (in-list (i-asm-bind i))])
         (define v (car bind))
         (define p (hash-ref vreg->preg v #f))
         (and p
              (not (hash-has-key? existing v))
              (not (hash-has-key? used-pregs p))
              (begin (hash-set! used-pregs p #t)
                     (list 'fixed-reg v p)))))
     (define fixed* (filter values fixed))
     (if (null? fixed*)
         i
         (struct-copy i-asm i [instrs (append fixed* (i-asm-instrs i))]))]
    [else i]))

(define (merge-vregs entries)
  (define h (make-hash))
  (for ([e (in-list entries)])
    (for ([(name v) (in-hash (vblock-vregs (asm-entry-vblock e)))])
      (define old (hash-ref h name #f))
      (when (and old (not (type-equal? (vreg-type old) (vreg-type v))))
        (errorf "vreg ~a has inconsistent types across asm blocks: ~a vs ~a"
                name (type->string (vreg-type old)) (type->string (vreg-type v))))
      (unless old (hash-set! h name v))))
  h)

;; 返回“跨 asm 块 temp”的 vreg 名集合。
;; entries : (listof asm-entry)，vblock 可为 #f
(define (check-temp-scope! c entries)
  (define blocks (for/hash ([b (in-list (bir-code-blocks c))])
                   (values (bir-block-label b) b)))
  (define by-name (make-hash))   ; name -> (list block-label ...)
  (for ([e (in-list entries)])
    (for ([b (in-list (i-asm-bind (asm-entry-raw e)))]
          #:when (eq? (cadr b) 'temp))
      (define n (car b))
      (hash-update! by-name n (lambda (xs) (cons (asm-entry-block e) xs)) '())))
  (define cross (make-hash))
  (for ([(n ids) (in-hash by-name)])
    (define bs (remove-duplicates ids))
    (cond
      [(> (length bs) 1)
       (errorf "temp vreg ~a spans multiple BIR blocks; cross-block temp is not supported yet" n)]
      [else
       (define count (length ids))
       (when (> count 1)
         (define b (hash-ref blocks (car bs)))
         (when (or (ormap (lambda (i) (or (i-call? i) (i-call-ptr? i))) (bir-block-instrs b))
                   (i-tailcall? (bir-block-term b))
                   (i-tailcall-ptr? (bir-block-term b)))
           (errorf "temp vreg ~a crosses asm blocks with a call in BIR block ~a; not supported"
                   n (car bs)))
         (hash-set! cross n #t))]))
  cross)

;; 当存在跨 asm temp 时：
;;   - 跨块 temp 只能用 cross-asm-registers；
;;   - 其它 vreg 不能用这些寄存器，避免在 asm 块之间被覆盖。
(define (restrict-cross-registers! lv vregs cross)
  (cond
    [(zero? (hash-count cross)) lv]
    [else
     (define cross-set (for/hash ([p (in-list cross-asm-registers)]) (values p #t)))
     (define general (filter (lambda (p) (not (hash-has-key? cross-set p)))
                             allocatable-registers))
     (define forbidden (make-hash))
     (for ([(name _v) (in-hash vregs)])
       (define base (hash-ref (liveness-forbidden lv) name (make-hash)))
       (define extra
         (if (hash-has-key? cross name)
             (for/hash ([p (in-list general)]) (values p #t))
             cross-set))
       (hash-set! forbidden name (hash-union base extra)))
     ;; fixed-reg 不能和专用寄存器冲突
     (for ([(name p) (in-hash (liveness-fixed lv))])
       (when (hash-has-key? (hash-ref forbidden name (make-hash)) p)
         (errorf "vreg ~a fixed to ~a conflicts with cross-asm register reservation" name p)))
     (liveness (liveness-live-in lv) (liveness-live-out lv)
               (liveness-interference lv) forbidden (liveness-fixed lv))]))

(define (elaborate-block b layout entry-by-raw colors #:native native-fn)
  (struct-copy bir-block b
               [instrs (for/list ([i (in-list (bir-block-instrs b))])
                         (elaborate-instr i layout entry-by-raw colors #:native native-fn))]))

(define (elaborate-instr i layout entry-by-raw colors #:native native-fn)
  (cond
    [(i-asm? i)
     (define entry (hash-ref entry-by-raw i
                             (lambda () (errorf "internal: missing asm entry"))))
     (define vb (asm-entry-vblock entry))
     (define bind* (for/list ([b (in-list (vblock-binds vb))])
                     (define v (vreg-name (vbind-vreg b)))
                     (define preg (hash-ref colors v (lambda () (errorf "unallocated vreg ~a" v))))
                     (define key (vbind-source b))
                     (define slot
                       (cond [(not key) #f]
                             [(slot? key) key]
                             [else (or (layout-slot layout key)
                                       (errorf "asm bind key has no slot: ~a" (key-name key)))]))
                     (list preg (vbind-mode b) slot (vreg-type (vbind-vreg b)))))
     (define instrs
       (append*
        (for/list ([ins (in-list (i-asm-instrs i))])
          (cond
            [(and (pair? ins) (eq? (car ins) 'fixed-reg)) '()]
            [else
             (define rewritten (rewrite-vregs ins colors))
             (native-fn rewritten)]))))
     (i-asm bind* (i-asm-effects i) instrs)]
    [else i]))

(define (rewrite-vregs x colors)
  (cond
    [(symbol? x) (hash-ref colors x x)]
    [(list? x) (map (lambda (e) (rewrite-vregs e colors)) x)]
    [else x]))
