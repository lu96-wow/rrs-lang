#lang racket/base
(require rackunit racket/list "../frontend/api.rkt" "../typecheck/api.rkt" "../regalloc/api.rkt" "../asm-region/api.rkt" "../layout/api.rkt" "../backend/api.rkt" "../lang/rt/api.rkt" "../lang/asm/api.rkt" "../core/api.rkt" "../types/api.rkt" "../common/api.rkt" "../liveness/api.rkt")




;; machine liveness：upward-exposed block use、live interval 边界、跨块合并。



(define s64 (int-type-by-name 's64))

(define (mk-slot name off)
  (slot 'raw s64 #f #t name off 8 8))

(define a (mk-slot 'a 24))
(define b (mk-slot 'b 32))
(define c (mk-slot 'c 40))
(define d (mk-slot 'd 48))
(define e (mk-slot 'e 56))
(define s (mk-slot 's 64))
(define t (mk-slot 't 72))

(define (mi pos uses defs)
  (minstr pos 'b0 #f 'bir uses defs (hash) #f))

(define (mfunc* blocks instrs)
  (mfunc #f blocks (list->vector instrs)))

;; ---------------------------------------------------------------------------
;; 块内先 def 后 use：不能进入 live-in

(define instrs1
  (list (mi 0 '() (list a))
        (mi 1 (list a) (list b))
        (mi 2 (list b) '())))
(define m1 (mfunc* (list (mblock 'b0 0 3 instrs1 '())) instrs1))
(define lv1 (machine-liveness m1))
(define in1 (hash-ref (mliveness-live-in lv1) 'b0))

(check-false (hash-has-key? in1 a))
(check-false (hash-has-key? in1 b))
(check-false (hash-has-key? (vector-ref (mliveness-live-before lv1) 0) a))

(define intervals1 (live-intervals m1 lv1))
(check-equal? (live-interval-ranges (hash-ref intervals1 a)) '((0 . 1)))
(check-equal? (live-interval-ranges (hash-ref intervals1 b)) '((1 . 2)))

;; a 在 pos1 被读、b 在 pos1 被写，必须干涉。
(define g1 (interference-from-intervals (hash a #t b #t c #t) intervals1))
(check-true (graph-adjacent? g1 a b))
(check-false (graph-adjacent? g1 a c))

;; ---------------------------------------------------------------------------
;; 块内 use-before-def：必须进入 live-in

(define instrs2
  (list (mi 0 (list d) '())
        (mi 1 '() (list d))
        (mi 2 (list e) '())))
(define m2 (mfunc* (list (mblock 'b0 0 3 instrs2 '())) instrs2))
(define lv2 (machine-liveness m2))
(define in2 (hash-ref (mliveness-live-in lv2) 'b0))

(check-true (hash-has-key? in2 d))
(check-true (hash-has-key? in2 e))

(define intervals2 (live-intervals m2 lv2))
(check-equal? (live-interval-ranges (hash-ref intervals2 d)) '((0 . 1)))
;; e 在块内没有定义，只在 pos2 使用；从块入口到使用点都必须是 live。
(check-equal? (live-interval-ranges (hash-ref intervals2 e)) '((0 . 2)))

;; ---------------------------------------------------------------------------
;; 只有布局相邻且 CFG 有边的块才能合并 range。
;; b0 -> b2 是 CFG 边，但中间夹着 b1；s 的区间不能被合并成 (0 . 5)。

(define b0-instrs
  (list (mi 0 '() (list s))
        (mi 1 (list s) '())))
(define b1-instrs
  (list (mi 2 '() (list t))
        (mi 3 (list t) '())))
(define b2-instrs
  (list (mi 4 (list s) '())
        (mi 5 (list s) '())))
(define blocks3
  (list (mblock 'b0 0 2 b0-instrs '(b2))
        ;; b1 不能到达 b2，否则 s 会经后继边成为 b1 的 live-in。
        (mblock 'b1 2 4 b1-instrs '())
        (mblock 'b2 4 6 b2-instrs '())))
(define m3 (mfunc* blocks3 (append b0-instrs b1-instrs b2-instrs)))
(define lv3 (machine-liveness m3))
(define intervals3 (live-intervals m3 lv3))

(check-equal? (live-interval-ranges (hash-ref intervals3 s))
              '((0 . 1) (4 . 5)))
(check-equal? (live-interval-ranges (hash-ref intervals3 t))
              '((2 . 3)))

(printf "liveness-test: ok\n")
