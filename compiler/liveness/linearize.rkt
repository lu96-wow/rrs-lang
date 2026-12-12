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
    [(? i-copy-at?) (values (uses (i-copy-at-dst i) (i-copy-at-src i)) '())]
    [(? i-zero?) (values '() (def (i-zero-dst i)))]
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

(define (linearize-code c #:extra-events [extra-events #f])
  (define rev-positions '())
  (define blocks '())
  (define next-pos 0)
  (define (emit! block datum kind uses defs clobbers [src (i-src datum)])
    (define m (make-minstr next-pos block datum kind uses defs clobbers src))
    (set! rev-positions (cons m rev-positions))
    (set! next-pos (add1 next-pos))
    m)
  (define (emit-extra! block ev)
    (emit! block
           (mevent-datum ev)
           (mevent-kind ev)
           (mevent-uses ev)
           (mevent-defs ev)
           (mevent-clobbers ev)
           (mevent-src ev)))
  (for ([b (in-list (bir-code-blocks c))])
    (define label (bir-block-label b))
    (define start next-pos)
    (define instrs
      (append*
       (for/list ([i (in-list (bir-block-instrs b))])
         (define-values (u d) (bir-instr-use-def i))
         (define main
           (emit! label i
                  (if (i-asm? i) 'asm 'bir)
                  u d
                  (if (i-asm? i) (asm-clobbers i) (make-hash))))
         (define extra (and extra-events (extra-events i)))
         (append (list main)
                 (for/list ([ev (in-list (or extra '()))])
                   (emit-extra! label ev))))))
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
