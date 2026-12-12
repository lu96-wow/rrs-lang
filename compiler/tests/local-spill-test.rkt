#lang racket/base
(require rackunit racket/list "../frontend/api.rkt" "../typecheck/api.rkt" "../liveness/api.rkt" "../regalloc/api.rkt" "../asm-region/api.rkt" "../layout/api.rkt" "../backend/api.rkt" "../lang/rt/api.rkt" "../lang/asm/api.rkt" "../types/api.rkt" "../common/api.rkt" "../core/api.rkt")



;; 局部 interval spill：同一槽的不同 live interval 可以分别 home / memory。
;;
;; 三个场景：
;;   1. 单块、分离 lifetime：只有部分 interval 落回帧槽；
;;   2. 跨非相邻 CFG 边：home -> memory 时在源块末尾插 i-spill；
;;   3. 跨非相邻 CFG 边：memory -> home 时在目标块开头插 i-reload。



(define s64 (int-type-by-name 's64))

(define (const! s n) (i-const s n #f))
(define (use! acc s) (i-binop 'add acc acc s #f))

(define (all-instrs c)
  (bir-code-instrs c))

;; ---------------------------------------------------------------------------
;; 1. 单块：13 个值同时 live，后来逐个重定义 + 单独使用

(define b1 (make-builder))
(define slots1
  (for/list ([i (in-range 13)])
    (layout-add-temp! b1 s64 (string->symbol (format "s~a" i)))))
(define layout1 (layout-finish! b1))

(define defs1
  (for/list ([s (in-list slots1)] [i (in-naturals)])
    (const! s (add1 i))))
(define high1
  (for/list ([s (in-list slots1)])
    (use! (car slots1) s)))
(define low1
  (append*
   (for/list ([s (in-list slots1)] [i (in-naturals)])
     (list (const! s (+ 100 i))
           (use! (car slots1) s)))))
(define code1
  (bir-code '(test one) 'one '() s64 layout1 0
            (list (bir-block 0 (append defs1 high1 low1)
                             (i-ret (car slots1) #f) #f))
            #f))
(define mc1
  (car (machine-module-codes
        (assign-slot-registers (bir-module '(test) '() (list code1))))))
(define c1 (machine-code-code mc1))
(define a1 (machine-code-slot-alloc mc1))

(check-true (hash? (slot-allocation-regs a1)))
(check-true (positive? (hash-count (slot-allocation-regs a1))))
(check-true (hash? (slot-allocation-instr-homes a1)))

(define split-home?
  (for/or ([slot (in-hash-keys (slot-allocation-regs a1))])
    (define vals
      (for/list ([(i h) (in-hash (slot-allocation-instr-homes a1))])
        (hash-ref h slot #f)))
    (and (for/or ([v (in-list vals)]) v)
         (for/or ([v (in-list vals)]) (not v)))))
(check-true split-home?)

;; ---------------------------------------------------------------------------
;; 2/3. 跨非相邻 CFG 边：b0 -> b2，b1 在布局上夹在中间但不参与该边。

(define (cfg-code b0-uses)
  (define b (make-builder))
  (define ps
    (for/list ([i (in-range 15)])
      (layout-add-temp! b s64 (string->symbol (format "p~a" i)))))
  (define s (layout-add-temp! b s64 's))
  (define layout (layout-finish! b))
  (define b0
    (bir-block 0
               (append (list (const! s 7))
                       (for/list ([_ (in-range b0-uses)]) (use! s s)))
               (i-jump 2 #f) #f))
  (define b1
    (bir-block 1
               (list (const! (car ps) 1) (use! (car ps) (car ps)))
               (i-jump 1 #f) #f))
  (define b2
    (bir-block 2
               (append
                (for/list ([p (in-list ps)] [i (in-naturals)])
                  (const! p (+ 10 i)))
                (for/list ([p (in-list ps)])
                  (use! (car ps) p))
                (list (use! (car ps) s)))
               (i-ret (car ps) #f) #f))
  (define code
    (bir-code '(test cfg) 'cfg '() s64 layout 0 (list b0 b1 b2) #f))
  (machine-code-code
   (car (machine-module-codes
         (assign-slot-registers (bir-module '(test) '() (list code)))))))

;; b0 里 s 的区间更长 -> home 选 b0，b2 区间落内存 -> spill。
(define c-spill (cfg-code 40))
(check-true
 (pair? (filter i-spill? (all-instrs c-spill))))

;; b0 里 s 的区间很短 -> home 选 b2，b0 区间落内存 -> reload。
(define c-reload (cfg-code 1))
(check-true
 (pair? (filter i-reload? (all-instrs c-reload))))

;; 混合前驱：同一个 join 块，一个前驱 home、一个前驱 memory。
;; home 前驱末尾必须先 spill，join 块开头再 reload。
(define (mixed-cfg-code)
  (define b (make-builder))
  (define ps
    (for/list ([i (in-range 20)])
      (layout-add-temp! b s64 (string->symbol (format "p~a" i)))))
  (define s (layout-add-temp! b s64 's))
  (define layout (layout-finish! b))
  (define b0
    (bir-block 0
               (append (list (const! s 7))
                       (for/list ([_ (in-range 5)]) (use! s s)))
               (i-jump 3 #f) #f))
  (define b1
    (bir-block 1
               (append
                (list (const! s 8))
                (for/list ([p (in-list ps)] [i (in-naturals)])
                  (const! p (+ 10 i)))
                (for/list ([p (in-list ps)])
                  (use! (car ps) p))
                (list (use! (car ps) s)))
               (i-jump 3 #f) #f))
  (define b2
    (bir-block 2
               (list (const! (car ps) 1) (use! (car ps) (car ps)))
               (i-jump 2 #f) #f))
  (define b3
    (bir-block 3
               (append (for/list ([_ (in-range 6)]) (use! s s))
                       (list (use! s s)))
               (i-ret s #f) #f))
  (define code
    (bir-code '(test mixed) 'mixed '() s64 layout 0
              (list b0 b1 b2 b3) #f))
  (machine-code-code
   (car (machine-module-codes
         (assign-slot-registers (bir-module '(test) '() (list code)))))))

(define c-mixed (mixed-cfg-code))
(define (block-with label pred)
  (for/first ([b (in-list (bir-code-blocks c-mixed))]
              #:when (= (bir-block-label b) label))
    (and (for/or ([i (in-list (bir-block-instrs b))]) (pred i)) #t)))
(check-true (block-with 0 i-spill?))
(check-true (block-with 3 i-reload?))

(for ([c (in-list (list c-spill c-reload c-mixed))])
  (for ([i (in-list (all-instrs c))] #:when (or (i-spill? i) (i-reload? i)))
    (check-pred source? (i-src i))
    (check-eq? (source-origin (i-src i)) 'derived)))

(printf "local-spill-test: ok\n")
