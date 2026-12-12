#lang racket/base

;; BIR -> machine 视图：确定顺序 + SlotIndex + use/def/clobber。

(provide linearize-code
         bir-instr-use-def
         bir-term-use-def
         asm-clobbers
         canonical-preg)

(require racket/list
         racket/match
         "../common/api.rkt"
         "../core/api.rkt"
         "../asm-region/region-model.rkt"
         "machine-view.rkt")

(define (errorf fmt . args) (apply error 'machine-linearize fmt args))

(define preg-alias
  (hash 's0 'x8 's1 'x9
        'a1 'x11 'a2 'x12 'a3 'x13 'a4 'x14 'a5 'x15 'a6 'x16 'a7 'x17
        't4 'x29 't5 'x30))

(define (canonical-preg p) (hash-ref preg-alias p p))

(define (slot-list xs)
  (for/list ([x (in-list xs)] #:when (slot? x)) x))

(define (bir-instr-use-def i)
  (define (uses . xs) (slot-list xs))
  (define def (lambda (s) (if (slot? s) (list s) '())))
  (match i
    [(? i-const?) (values '() (def (i-const-dst i)))]
    [(? i-mov?) (values (uses (i-mov-src i)) (def (i-mov-dst i)))]
    [(? i-binop?) (values (uses (i-binop-a i) (i-binop-b i)) (def (i-binop-dst i)))]
    [(? i-norm?) (values (uses (i-norm-src i)) (def (i-norm-dst i)))]
    [(? i-cmp?) (values (uses (i-cmp-a i) (i-cmp-b i)) (def (i-cmp-dst i)))]
    [(? i-load?) (values (uses (i-load-addr i) (i-load-off i)) (def (i-load-dst i)))]
    [(? i-store?) (values (uses (i-store-addr i) (i-store-off i) (i-store-src i)) '())]
    [(? i-addrof?) (values '() (def (i-addrof-dst i)))]
    [(? i-addr?) (values (uses (i-addr-base i) (i-addr-off i)) (def (i-addr-dst i)))]
    [(? i-label?) (values '() '())]
    [(? i-jump?) (values '() '())]
    [(? i-brz?) (values (uses (i-brz-a i)) '())]
    [(? i-brnz?) (values (uses (i-brnz-a i)) '())]
    [(? i-call?) (values (slot-list (i-call-rands i)) (def (i-call-dst i)))]
    [(? i-tailcall?) (values (slot-list (i-tailcall-rands i)) '())]
    [(? i-ret?) (values (slot-list (list (i-ret-value i))) '())]
    [(? i-global-get?) (values '() (def (i-global-get-dst i)))]
    [(? i-global-set?) (values (uses (i-global-set-src i)) '())]
    [(? i-spill?) (values '() '())]
    [(? i-reload?) (values '() '())]
    [(? i-asm?)
     (define u '())
     (define d '())
     (for ([bind (in-list (i-asm-bind i))])
       (match-define (list _v mode source _type) bind)
       (when (slot? source)
         (when (memq mode '(in inout)) (set! u (cons source u)))
         (when (memq mode '(out inout)) (set! d (cons source d)))))
     (values (reverse u) (reverse d))]
    [_ (values '() '())]))

(define (bir-term-use-def t)
  (define (uses . xs) (slot-list xs))
  (match t
    [(? i-brz?) (values (uses (i-brz-a t)) '())]
    [(? i-brnz?) (values (uses (i-brnz-a t)) '())]
    [(? i-ret?) (values (uses (i-ret-value t)) '())]
    [(? i-tailcall?) (values (slot-list (i-tailcall-rands t)) '())]
    [else (values '() '())]))

(define (asm-clobbers i)
  (for/fold ([h (make-hash)]) ([ins (in-list (i-asm-instrs i))])
    (match (asm-instr-datum ins)
      [(list 'fixed-reg _v preg)
       (hash-set! h (canonical-preg preg) #t)
       h]
      [_ h])))

(define (make-minstr pos block datum kind uses defs clobbers src)
  (minstr pos block datum kind uses defs clobbers src))

(define (asm-vreg-map cr)
  (for/hash ([b (in-list (ar-checked-region-binds cr))])
    (values (ar-bind-name b)
            (asm-vreg (ar-checked-region-id cr) (ar-bind-name b)))))

(define (asm-vreg-set xs vregs)
  (for/list ([x (in-list xs)] #:when (hash-has-key? vregs x))
    (hash-ref vregs x)))

(define (asm-instr-clobbers ai vregs)
  (for/fold ([h (make-hash)])
            ([x (in-list (ar-instr-writes ai))]
             #:unless (hash-has-key? vregs x))
    (hash-set! h (canonical-preg x) #t)
    h))

;; 展开一个 i-asm：主 minstr 保留 BIR 边界上的 slot 读写；内部 raw 指令
;; 各占一个位置，只描述 vreg 的 use/def。fixed-reg 伪指令已在 checked
;; region 中提升为 fixed 声明，不再进入指令流。
(define (asm-minstrs label i cr emit!)
  (define vregs (asm-vreg-map cr))
  (define-values (u d) (bir-instr-use-def i))
  (define main (emit! label i 'asm u d (asm-clobbers i) (i-src i)))
  ;; in/inout 和 fixed vreg 在 region 入口被定义。显式给它们在入口一个
  ;; def，避免 machine liveness 把它们向前传播到整个基本块，造成与
  ;; asm 之前的 BIR 槽无谓干涉。
  (define entry-live
    (remove-duplicates
     (append
      (for/list ([b (in-list (ar-checked-region-binds cr))]
                 #:when (memq (ar-bind-mode b) '(in inout)))
        (hash-ref vregs (ar-bind-name b)))
      (for/list ([f (in-list (ar-checked-region-fixed cr))])
        (hash-ref vregs (ar-fixed-name f))))))
  (define start
    (if (null? entry-live)
        '()
        (list (emit! label #f 'asm-start '() entry-live (make-hash) (i-asm-src i)))))
  (define body
    (for/list ([ai (in-list (ar-checked-region-instrs cr))])
      (emit! label ai 'asm-sub
             (asm-vreg-set (ar-instr-reads ai) vregs)
             (asm-vreg-set (ar-instr-writes ai) vregs)
             (asm-instr-clobbers ai vregs)
             (ar-instr-src ai))))
  ;; fixed / out / inout 默认活到 region 末尾。用末尾的合成 use 把这段
  ;; 生命期显式交给 machine liveness，而不是在 region 层另行特判。
  (define end-live
    (remove-duplicates
     (for/list ([name (in-list (ar-checked-region-end-live cr))]
                #:when (hash-has-key? vregs name))
       (hash-ref vregs name))))
  (define end
    (if (null? end-live)
        '()
        (list (emit! label #f 'asm-end end-live '() (make-hash) (i-asm-src i)))))
  (append (list main) start body end))

(define (linearize-code c #:asm-checked [asm-checked #f])
  (define rev-positions '())
  (define blocks '())
  (define next-pos 0)
  (define (emit! block datum kind uses defs clobbers [src (i-src datum)])
    (define m (make-minstr next-pos block datum kind uses defs clobbers src))
    (set! rev-positions (cons m rev-positions))
    (set! next-pos (add1 next-pos))
    m)
  (for ([b (in-list (bir-code-blocks c))])
    (define label (bir-block-label b))
    (define start next-pos)
    (define instrs
      (append*
       (for/list ([i (in-list (bir-block-instrs b))])
         (define cr (and (i-asm? i) asm-checked (hash-ref asm-checked i #f)))
         (if cr
             (asm-minstrs label i cr emit!)
             (let-values ([(u d) (bir-instr-use-def i)])
               (list (emit! label i 'bir u d
                            (if (i-asm? i) (asm-clobbers i) (make-hash)))))))))
    (define term
      (and (bir-block-term b)
           (let-values ([(u d) (bir-term-use-def (bir-block-term b))])
             (emit! label (bir-block-term b) 'term u d (make-hash)))))
    (set! blocks
          (cons (mblock label start next-pos
                        (append instrs (if term (list term) '()))
                        (bir-successors c b))
                blocks)))
  (define ordered-blocks (reverse blocks))
  (define pos-vector (list->vector (reverse rev-positions)))
  (mfunc c ordered-blocks pos-vector))
