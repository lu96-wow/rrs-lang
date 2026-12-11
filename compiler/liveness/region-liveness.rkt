#lang racket/base

;; asm-region 直线 liveness / 干涉图。
;;
;; 这里没有 CFG：region 是直线块。跨 region 的值必须走 rt 槽，
;; 由 BIR 层做 CFG liveness。

(provide (struct-out ar-liveness)
         region-liveness)

(require racket/list
         racket/match
         "../common/api.rkt"
         "../asm-region/region-model.rkt")

(define (errorf fmt . args) (apply error 'asm-region-analysis fmt args))

(struct ar-liveness (live-in live-out interference forbidden fixed end-live)
  #:transparent)

(define (vreg-set names vregs)
  (for/hash ([x (in-list names)] #:when (hash-has-key? vregs x))
    (values x #t)))

(define (region-liveness cr
                         #:physical-register? [physical-register? (lambda (_x) #f)]
                         #:normalize-preg [normalize values])
  (define instrs (list->vector (ar-checked-region-instrs cr)))
  (define n (vector-length instrs))
  (define vregs (for/hash ([b (in-list (ar-checked-region-binds cr))])
                  (values (ar-bind-name b) #t)))
  (define end-live
    (for/hash ([name (in-list (ar-checked-region-end-live cr))])
      (values name #t)))
  (define fixed
    (for/hash ([f (in-list (ar-checked-region-fixed cr))])
      (values (ar-fixed-name f)
              (normalize (ar-fixed-preg f)))))
  (define live-in (for/vector ([_ (in-range n)]) (make-hash)))
  (define live-out (for/vector ([_ (in-range n)]) (make-hash)))
  (define forbidden
    (for/hash ([name (in-hash-keys vregs)]) (values name (make-hash))))
  (for ([i (in-range (sub1 n) -1 -1)])
    (define ins (vector-ref instrs i))
    (define outs (if (= i (sub1 n))
                     end-live
                     (vector-ref live-in (add1 i))))
    (vector-set! live-out i outs)
    (define reads (vreg-set (ar-instr-reads ins) vregs))
    (define writes (vreg-set (ar-instr-writes ins) vregs))
    (vector-set! live-in i (hash-union reads (hash-minus outs writes)))
    (define clobbers
      (for/list ([x (in-list (ar-instr-writes ins))]
                 #:unless (hash-has-key? vregs x))
        (normalize x)))
    (for ([v (in-list (append (hash-keys (vector-ref live-in i))
                              (hash-keys outs)))])
      (for ([p (in-list clobbers)])
        (when (physical-register? p)
          (hash-set! (hash-ref forbidden v) p #t)))))
  (define g (make-graph))
  (for ([name (in-hash-keys vregs)]) (graph-add-vertex! g name))
  (for ([i (in-range n)])
    (define ins (vector-ref instrs i))
    ;; def 与 live-out 也必须干涉：写入一个 vreg 会覆盖同一物理寄存器里
    ;; 仍然活着的另一个 vreg。fixed vreg 默认 live 到 region 末尾，因此
    ;; 它会对整个 region 形成约束，不需要单独分析 fixed 的最后使用点。
    (define live (hash-union (hash-union (vreg-set (ar-instr-reads ins) vregs)
                                         (vreg-set (ar-instr-writes ins) vregs))
                             (vector-ref live-out i)))
    (define names (hash-keys live))
    (for* ([a (in-list names)] [b (in-list names)] #:unless (equal? a b))
      (graph-add-edge! g a b)))
  (ar-liveness live-in live-out g forbidden fixed end-live))
