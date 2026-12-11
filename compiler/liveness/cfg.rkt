#lang racket/base

;; machine CFG liveness + live interval。

(provide machine-liveness
         live-intervals
         interference-from-intervals
         interval-overlap?)

(require racket/list
         racket/match
         "../common/api.rkt"
         "machine-view.rkt")

(define (errorf fmt . args) (apply error 'machine-liveness fmt args))

(define (hash-of xs)
  (for/hash ([x (in-list xs)]) (values x #t)))

(define (minstr-use-def m)
  (values (hash-of (minstr-uses m)) (hash-of (minstr-defs m))))

;; block use 必须是 upward-exposed use：只算“在本块首次 def 之前”的 use。
;; 先 def 后 use 的局部槽不能进入 IN[b]，否则每个块内临时量都会看起来从
;; 块入口就 live，干涉图和 spill 都会被放大。
(define (block-use-def b)
  (for/fold ([u (make-hash)] [d (make-hash)])
            ([m (in-list (mblock-instrs b))])
    (define-values (mu md) (minstr-use-def m))
    (values (hash-union u (hash-minus mu d))
            (hash-union d md))))

(define (machine-liveness m)
  (define blocks (mfunc-blocks m))
  (define positions (mfunc-positions m))
  (define by-label (for/hash ([b (in-list blocks)]) (values (mblock-label b) b)))
  (define live-in (make-hash))
  (define live-out (make-hash))
  (for ([b (in-list blocks)])
    (hash-set! live-in (mblock-label b) (make-hash))
    (hash-set! live-out (mblock-label b) (make-hash)))
  (define (succ-union b)
    (for/fold ([h (make-hash)]) ([s (in-list (mblock-succs b))])
      (hash-union! h (hash-ref live-in s (make-hash)))))
  (define (step!)
    (define changed? #f)
    (for ([b (in-list blocks)])
      (define id (mblock-label b))
      (define out (succ-union b))
      (define-values (u d) (block-use-def b))
      (define in0 (hash-union u (hash-minus out d)))
      (unless (and (equal? out (hash-ref live-out id))
                   (equal? in0 (hash-ref live-in id)))
        (set! changed? #t)
        (hash-set! live-out id out)
        (hash-set! live-in id in0)))
    changed?)
  (let loop () (when (step!) (loop)))
  (define before (make-vector (vector-length positions)))
  (define after (make-vector (vector-length positions)))
  (for ([b (in-list blocks)])
    ;; 逐指令活跃集从 live-out 反向计算：
    ;;   before = use ∪ (after - def)
    ;; 正向从 live-in 推进会把块的最终活跃集错误地扩展到前面的指令。
    (define live (hash-ref live-out (mblock-label b)))
    (for ([mi (in-list (reverse (mblock-instrs b)))])
      (define pos (minstr-pos mi))
      (vector-set! after pos live)
      (define-values (u d) (minstr-use-def mi))
      (set! live (hash-union u (hash-minus live d)))
      (vector-set! before pos live)))
  (mliveness live-in live-out before after))

;; 位置 p 是否属于该 slot 的 live range。
(define (live-at? slot pos lv positions)
  (define mi (vector-ref positions pos))
  (or (hash-has-key? (vector-ref (mliveness-live-before lv) pos) slot)
      (hash-has-key? (vector-ref (mliveness-live-after lv) pos) slot)
      (and (memq slot (minstr-uses mi)) #t)
      (and (memq slot (minstr-defs mi)) #t)))

(define (block-ranges slot b lv positions)
  (let loop ([p (mblock-start b)] [start #f] [ranges '()])
    (cond
      [(= p (mblock-end b))
       (reverse (if start
                    (cons (cons start (sub1 p)) ranges)
                    ranges))]
      [(live-at? slot p lv positions)
       (loop (add1 p) (or start p) ranges)]
      [start
       (loop (add1 p) #f (cons (cons start (sub1 p)) ranges))]
      [else (loop (add1 p) #f ranges)])))

(define (merge-block-ranges entries)
  (let loop ([es entries] [out '()] [prev-block #f] [prev-range #f])
    (cond
      [(null? es)
       (reverse (if prev-range (cons prev-range out) out))]
      [else
       (define b (caar es))
       (define r (cdar es))
       (cond
         [(and prev-range
               prev-block
               (not (eq? prev-block b))
               ;; b 必须是布局上的下一个块；否则中间块即使没有该 slot
               ;; 的 range，也会被错误地并进区间。
               (= (mblock-start b) (mblock-end prev-block))
               (= (cdr prev-range) (sub1 (mblock-end prev-block)))
               (= (car r) (mblock-start b))
               (memq (mblock-label b) (mblock-succs prev-block)))
          (loop (cdr es) out b (cons (car prev-range) (cdr r)))]
         [else
          (loop (cdr es)
                (if prev-range (cons prev-range out) out)
                b r)])])))

(define (live-intervals m lv)
  (define positions (mfunc-positions m))
  (define slots (make-hash))
  (for ([mi (in-vector positions)])
    (for ([s (in-list (minstr-uses mi))]) (hash-set! slots s #t))
    (for ([s (in-list (minstr-defs mi))]) (hash-set! slots s #t))
    (for ([s (in-hash-keys (vector-ref (mliveness-live-before lv) (minstr-pos mi)))])
      (hash-set! slots s #t))
    (for ([s (in-hash-keys (vector-ref (mliveness-live-after lv) (minstr-pos mi)))])
      (hash-set! slots s #t)))
  (for/hash ([slot (in-hash-keys slots)])
    (define entries
      (append*
       (for/list ([b (in-list (mfunc-blocks m))])
         (for/list ([r (in-list (block-ranges slot b lv positions))])
           (cons b r)))))
    (values slot (live-interval slot (merge-block-ranges entries)))))

(define (ranges-overlap? a b)
  (for/or ([ra (in-list a)] [rb (in-list b)])
    (and (<= (car ra) (cdr rb))
         (<= (car rb) (cdr ra)))))

(define (interval-overlap? a b)
  (ranges-overlap? (live-interval-ranges a) (live-interval-ranges b)))

(define (interference-from-intervals candidates intervals)
  (define g (make-graph))
  (for ([s (in-hash-keys candidates)]) (graph-add-vertex! g s))
  (define xs (for/list ([s (in-hash-keys candidates)]
                        #:when (hash-has-key? intervals s))
               (hash-ref intervals s)))
  (for* ([a (in-list xs)] [b (in-list xs)] #:unless (equal? (live-interval-slot a)
                                                            (live-interval-slot b)))
    (when (interval-overlap? a b)
      (graph-add-edge! g (live-interval-slot a) (live-interval-slot b))))
  g)
