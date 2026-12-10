#lang racket/base

;; vasm 图着色寄存器分配（0011 §10.8）
;;
;; 先不 spill：没有颜色就报错。fixed-reg 是硬约束。

(provide allocatable-registers
         allocate-block)

(require racket/list
         racket/match
         "model.rkt"
         "analysis.rkt")

(define (errorf fmt . args) (apply error 'vasm-regalloc fmt args))

;; x0/ra/sp/gp/tp 与 s7-s11 不参与自动分配。
(define allocatable-registers
  (map (lambda (n) (string->symbol (format "x~a" n)))
       '(5 6 7 10 11 12 13 14 15 16 17 18 19 20 21 22 28 29 30 31)))

(define (degree g v) (hash-count (hash-ref g v (make-hash))))

(define (sorted-vregs vs g)
  (sort (hash-keys vs)
        (lambda (a b)
          (define da (degree g a))
          (define db (degree g b))
          (if (= da db) (string<? (symbol->string a) (symbol->string b)) (> da db)))))

(define (hash-copy* h)
  (for/fold ([m (make-hash)]) ([(k v) (in-hash h)]) (hash-set! m k v) m))

(define (hash-union a b)
  (for/fold ([h (hash-copy* a)]) ([(k v) (in-hash b)]) (hash-set! h k v) h))

(define (allocate-block vb #:available [available allocatable-registers]
                            #:normalize-preg [normalize values])
  (define lv (block-liveness vb #:normalize-preg normalize))
  (define g (liveness-interference lv))
  (define forbidden (liveness-forbidden lv))
  (define fixed (liveness-fixed lv))
  (define colors (make-hash))
  (define used-fixed (for/hash ([(v p) (in-hash fixed)]) (values p #t)))
  (for ([(v p) (in-hash fixed)])
    (for ([n (in-hash-keys (hash-ref g v))])
      (when (equal? p (hash-ref fixed n #f))
        (errorf "fixed-reg conflict: ~a and ~a both on ~a" v n p)))
    (hash-set! colors v p))
  (for ([v (in-list (sorted-vregs (vblock-vregs vb) g))])
    (unless (hash-has-key? colors v)
      (define neighbor-colors
        (for/hash ([n (in-hash-keys (hash-ref g v))]
                   #:when (hash-has-key? colors n))
          (values (hash-ref colors n) #t)))
      (define bad (hash-union (hash-ref forbidden v) used-fixed))
      (define bad* (hash-union bad neighbor-colors))
      (define pick (findf (lambda (p) (not (hash-has-key? bad* p))) available))
      (unless pick (errorf "no register for vreg ~a" v))
      (hash-set! colors v pick)))
  colors)
