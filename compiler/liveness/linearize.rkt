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
    [(? i-call-ptr?) (values (slot-list (cons (i-call-ptr-target i) (i-call-ptr-rands i)))
                             (def (i-call-ptr-dst i)))]
    [(? i-tailcall?) (values (slot-list (i-tailcall-rands i)) '())]
    [(? i-tailcall-ptr?) (values (slot-list (cons (i-tailcall-ptr-target i)
                                                  (i-tailcall-ptr-rands i))) '())]
    [(? i-ret?) (values (slot-list (list (i-ret-value i))) '())]
    [(? i-alloc?) (values (uses (i-alloc-size i)) (def (i-alloc-dst i)))]
    [(? i-global-get?) (values '() (def (i-global-get-dst i)))]
    [(? i-global-set?) (values (uses (i-global-set-src i)) '())]
    [(? i-trap?) (values (uses (i-trap-code i)) '())]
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
    [(? i-tailcall-ptr?) (values (slot-list (cons (i-tailcall-ptr-target t)
                                                  (i-tailcall-ptr-rands t))) '())]
    [(? i-trap?) (values (uses (i-trap-code t)) '())]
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

(define (linearize-code c)
  (define positions (make-vector 0))
  (define rev-positions '())
  (define blocks '())
  (define next-pos 0)
  (define (emit! block datum kind uses defs clobbers)
    (define m (make-minstr next-pos block datum kind uses defs clobbers
                           (i-src datum)))
    (set! rev-positions (cons m rev-positions))
    (set! next-pos (add1 next-pos))
    m)
  (for ([b (in-list (bir-code-blocks c))])
    (define label (bir-block-label b))
    (define start next-pos)
    (define instrs
      (for/list ([i (in-list (bir-block-instrs b))])
        (define-values (u d) (bir-instr-use-def i))
        (emit! label i 'bir u d (if (i-asm? i) (asm-clobbers i) (make-hash)))))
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
