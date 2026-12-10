#lang racket/base

;; vasm 的线性 liveness / 干涉图（0011 §10.8）
;;
;; asm block 是直线块，内部没有 CFG；这里做块内后向 liveness。
;; 全局分配器（regalloc.rkt）使用这里的干涉边和物理寄存器 clobber。

(provide (struct-out liveness)
         block-liveness
         merge-liveness)

(require racket/list
         racket/match
         "model.rkt")

(define (errorf fmt . args) (apply error 'vasm-analysis fmt args))

(struct liveness (live-in live-out interference forbidden fixed) #:transparent)
;; live-in/out : vector of hash vreg -> #t
;; interference: hash vreg -> hash vreg -> #t
;; forbidden   : hash vreg -> hash physical-reg -> #t
;; fixed       : hash vreg -> physical-reg

(define (hash-copy* h)
  (for/fold ([m (make-hash)]) ([(k v) (in-hash h)]) (hash-set! m k v) m))

(define (hash-union a b)
  (for/fold ([h (hash-copy* a)]) ([(k v) (in-hash b)]) (hash-set! h k v) h))

(define (hash-minus a b)
  (for/hash ([(k v) (in-hash a)] #:unless (hash-has-key? b k)) (values k v)))

(define (set->hash xs) (for/hash ([x (in-list xs)]) (values x #t)))

(define (add-edge! g a b)
  (unless (eq? a b)
    (hash-set! (hash-ref g a) b #t)
    (hash-set! (hash-ref g b) a #t)))

(define (block-liveness vb #:normalize-preg [normalize values])
  (define vs (vblock-vregs vb))
  (define instrs (list->vector (vblock-instrs vb)))
  (define n (vector-length instrs))
  (define (vregs-only xs) (for/list ([x (in-list xs)] #:when (hash-has-key? vs x)) x))
  (define (phys-only xs) (for/list ([x (in-list xs)] #:unless (hash-has-key? vs x)) (normalize x)))
  (define exit-live
    (for/hash ([b (in-list (vblock-binds vb))]
               #:when (memq (vbind-mode b) '(out inout)))
      (values (vreg-name (vbind-vreg b)) #t)))
  (define live-in (for/vector ([_ (in-range n)]) (make-hash)))
  (define live-out (for/vector ([_ (in-range n)]) (make-hash)))
  (define forbidden (for/hash ([name (in-hash-keys vs)]) (values name (make-hash))))
  (define fixed (make-hash))
  (for ([i (in-vector instrs)])
    (match (vinstr-instr i)
      [(list 'fixed-reg v preg) (hash-set! fixed v (normalize preg))]
      [_ (void)]))
  (for ([i (in-range (sub1 n) -1 -1)])
    (define ins (vector-ref instrs i))
    (define outs (if (= i (sub1 n)) exit-live (vector-ref live-in (add1 i))))
    (vector-set! live-out i outs)
    (define reads (set->hash (vregs-only (vinstr-reads ins))))
    (define writes (set->hash (vregs-only (vinstr-writes ins))))
    (vector-set! live-in i (hash-union reads (hash-minus outs writes)))
    (define clobbers (phys-only (vinstr-writes ins)))
    (for ([v (in-list (append (hash-keys (vector-ref live-in i))
                              (hash-keys outs)))])
      (for ([p (in-list clobbers)])
        (hash-set! (hash-ref forbidden v) p #t))))
  (define g (for/hash ([name (in-hash-keys vs)]) (values name (make-hash))))
  (for ([i (in-range n)])
    (define ins (vector-ref instrs i))
    (define outs (vector-ref live-out i))
    ;; 同一指令同时需要的值不能共享寄存器：reads ∪ live-out 形成团。
    (define live (hash-union (set->hash (vregs-only (vinstr-reads ins))) outs))
    (define names (hash-keys live))
    (for* ([a (in-list names)] [b (in-list names)] #:unless (equal? a b))
      (add-edge! g a b)))
  (liveness live-in live-out g forbidden fixed))

;; 函数级合并：同名的 vreg 在多个 asm 块里是同一个身份；
;; 干涉边、物理 clobber、fixed-reg 约束按并集合并。
(define (merge-liveness lvs)
  (define g (make-hash))
  (define forbidden (make-hash))
  (define fixed (make-hash))
  (for ([lv (in-list lvs)])
    (for ([(v edges) (in-hash (liveness-interference lv))])
      (unless (hash-has-key? g v) (hash-set! g v (make-hash)))
      (for ([n (in-hash-keys edges)])
        (hash-set! (hash-ref g v) n #t)))
    (for ([(v ps) (in-hash (liveness-forbidden lv))])
      (unless (hash-has-key? forbidden v) (hash-set! forbidden v (make-hash)))
      (for ([p (in-hash-keys ps)])
        (hash-set! (hash-ref forbidden v) p #t)))
    (for ([(v p) (in-hash (liveness-fixed lv))])
      (define old (hash-ref fixed v #f))
      (when (and old (not (equal? old p)))
        (errorf "fixed-reg conflict for vreg ~a: ~a vs ~a" v old p))
      (hash-set! fixed v p)))
  (liveness (vector) (vector) g forbidden fixed))
