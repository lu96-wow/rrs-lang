#lang racket/base

;; MIR liveness：CFG 定点 + 逐指令 live-before/after + vreg ranges。
;;
;; MIR 是唯一分配前活跃性分析。
;; use/def 中同时允许 mir-vreg 与 preg；ranges 只对 vreg 生成。

(provide (struct-out mir-liveness-info)
         (struct-out mir-position)
         mir-instr-use-def
         mir-instr-clobbers
         mir-successors
         mir-liveness
         mir-live-ranges
         mir-live-at?
         mir-block-of-pos)

(require racket/list
         racket/match
         "../common/api.rkt"
         "mir.rkt")

(define (errorf fmt . args) (apply error 'mir-liveness fmt args))

(struct mir-position (idx block instr) #:transparent)

;; live-before/after : vector pos -> hash key -> #t
;; positions         : vector pos -> mir-position
;; block-start/end   : hash block label -> pos
(struct mir-liveness-info
  (live-in live-out live-before live-after positions block-start block-end)
  #:transparent)

(define (hash-of xs)
  (for/hash ([x (in-list xs)]) (values x #t)))

(define (operand-defs x)
  (cond
    [(m-vreg? x) (list (m-vreg-v x))]
    [(m-preg? x) (list (m-preg-p x))]
    [else '()]))

(define (operand-uses x)
  (cond
    [(m-vreg? x) (list (m-vreg-v x))]
    [(m-preg? x) (list (m-preg-p x))]
    [else '()]))

(define (args-ref args i)
  (and (< i (length args)) (list-ref args i)))

;; 返回 (values uses defs)。clobbers 单独由 mir-instr-clobbers 给出。
(define (mir-instr-use-def instr)
  (define op (mir-instr-op instr))
  (define args (mir-instr-args instr))
  (define (u xs) (append* (map operand-uses xs)))
  (define (d xs) (append* (map operand-defs xs)))
  (case op
    [(li)
     (values '() (d (list (args-ref args 0))))]
    [(mov)
     (values (u (list (args-ref args 1)))
             (d (list (args-ref args 0))))]
    [(binop cmp)
     (values (u (list (args-ref args 2) (args-ref args 3)))
             (d (list (args-ref args 1))))]
    [(norm)
     (values (u (list (args-ref args 1)))
             (d (list (args-ref args 0))))]
    [(lea)
     (values (u (list (args-ref args 1) (args-ref args 2)))
             (d (list (args-ref args 0))))]
    [(lea-frame)
     (values '() (d (list (args-ref args 0))))]
    [(load)
     (values (u (list (args-ref args 2) (args-ref args 3)))
             (d (list (args-ref args 1))))]
    [(store)
     (values (u (list (args-ref args 1) (args-ref args 2) (args-ref args 3)))
             '())]
    [(copy-bytes)
     (values (u (list (args-ref args 0) (args-ref args 1))) '())]
    [(zero-bytes)
     (values (u (list (args-ref args 0))) '())]
    [(label jump)
     (values '() '())]
    [(brz brnz)
     (values (u (list (args-ref args 0))) '())]
    [(ret)
     (values (u (list (args-ref args 0))) '())]
    [(call)
     ;; stage-1 macro: (dst type sym rands ret-id)
     (values (u (list-ref args 3))
             (d (list (args-ref args 0))))]
    [(call-jump)
     ;; (target) ; def a0，clobbers 全体 caller-save
     (values '() (list 'a0))]
    [(tailcall)
     (values (u (list-ref args 1)) '())]
    [(tailjump)
     (values '() '())]
    [(save)
     (values (u (list (args-ref args 0))) '())]
    [(restore)
     (values '() (d (list (args-ref args 0))))]
    [(safepoint)
     (values '() '())]
    [(asm)
     ;; (raw-one name->vreg uses defs clobbers)
     (values (append* (map operand-uses (list-ref args 2)))
             (append* (map operand-defs (list-ref args 3))))]
    [(asm-start)
     ;; (fixed-defs)
     (values '() (append* (map operand-defs (list-ref args 0))))]
    [(asm-end)
     ;; (end-live)
     (values (append* (map operand-uses (list-ref args 0))) '())]
    [else (errorf "unknown MIR op in use-def: ~a" op)]))

;; call / asm / safepoint 的 clobber 集合。RA 之前的 barrier 插入用它；
;; liveness 不用 clobber 当 def。
(define (mir-instr-clobbers instr)
  (case (mir-instr-op instr)
    [(call call-jump)
     machine-registers]
    [(tailcall tailjump)
     machine-registers]
    [(safepoint)
     machine-registers]
    [(asm)
     (list-ref (mir-instr-args instr) 4)]
    [else '()]))

(define (mir-block-instrs+term b)
  (append (mir-block-instrs b)
          (if (mir-block-term b) (list (mir-block-term b)) '())))

(define (next-block-label c label)
  (define bs (mir-code-blocks c))
  (let loop ([xs bs])
    (cond
      [(null? xs) #f]
      [(eq? (mir-block-label (car xs)) label)
       (and (pair? (cdr xs)) (mir-block-label (cadr xs)))]
      [else (loop (cdr xs))])))

(define (mir-successors c b)
  (define t (mir-block-term b))
  (define next (next-block-label c (mir-block-label b)))
  (cond
    [(not t) (if next (list next) '())]
    [(eq? (mir-instr-op t) 'jump) (list (m-label-id (car (mir-instr-args t))))]
    [(memq (mir-instr-op t) '(brz brnz))
     (append (list (m-label-id (list-ref (mir-instr-args t) 1)))
             (if next (list next) '()))]
    [(eq? (mir-instr-op t) 'ret) '()]
    [(memq (mir-instr-op t) '(tailcall tailjump)) '()]
    [else '()]))

(define (block-use-def b)
  (for/fold ([u (make-hash)] [d (make-hash)])
            ([i (in-list (mir-block-instrs+term b))])
    (define-values (ui di) (mir-instr-use-def i))
    (define uh (hash-of ui))
    (define dh (hash-of di))
    (values (hash-union u (hash-minus uh d))
            (hash-union d dh))))

(define (mir-liveness c)
  (define blocks (mir-code-blocks c))
  (define by-label (for/hash ([b (in-list blocks)]) (values (mir-block-label b) b)))
  (define live-in (make-hash))
  (define live-out (make-hash))
  (for ([b (in-list blocks)])
    (hash-set! live-in (mir-block-label b) (make-hash))
    (hash-set! live-out (mir-block-label b) (make-hash)))
  (define (succ-union b)
    (for/fold ([h (make-hash)]) ([s (in-list (mir-successors c b))])
      (hash-union! h (hash-ref live-in s (make-hash)))))
  (define (step!)
    (define changed? #f)
    (for ([b (in-list blocks)])
      (define id (mir-block-label b))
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

  ;; 扁平位置：block 顺序 × instr/term 顺序。
  (define positions '())
  (define block-start (make-hash))
  (define block-end (make-hash))
  (define next-pos 0)
  (for ([b (in-list blocks)])
    (hash-set! block-start (mir-block-label b) next-pos)
    (for ([i (in-list (mir-block-instrs+term b))])
      (set! positions (cons (mir-position next-pos (mir-block-label b) i) positions))
      (set! next-pos (add1 next-pos)))
    (hash-set! block-end (mir-block-label b) next-pos))
  (define positions-vec (list->vector (reverse positions)))
  (define before (make-vector next-pos))
  (define after (make-vector next-pos))

  (for ([b (in-list blocks)])
    (define live (hash-ref live-out (mir-block-label b)))
    (for ([i (in-list (reverse (mir-block-instrs+term b)))])
      (define pos (for/first ([p (in-vector positions-vec)]
                              #:when (eq? (mir-position-instr p) i))
                    (mir-position-idx p)))
      (unless pos (errorf "missing position for MIR instr"))
      (vector-set! after pos live)
      (define-values (u d) (mir-instr-use-def i))
      (define uh (hash-of u))
      (define dh (hash-of d))
      (set! live (hash-union uh (hash-minus live dh)))
      (vector-set! before pos live)))

  (mir-liveness-info live-in live-out before after positions-vec block-start block-end))

;; ---------------------------------------------------------------------------
;; ranges

(define (mir-live-at? key pos lv)
  (define p (vector-ref (mir-liveness-info-positions lv) pos))
  (define instr (mir-position-instr p))
  (or (hash-has-key? (vector-ref (mir-liveness-info-live-before lv) pos) key)
      (hash-has-key? (vector-ref (mir-liveness-info-live-after lv) pos) key)
      (let-values ([(u d) (mir-instr-use-def instr)])
        (or (memq key u) (memq key d)))))

(define (mir-block-of-pos lv pos)
  (mir-position-block (vector-ref (mir-liveness-info-positions lv) pos)))

(define (block-ranges key b lv)
  (define start (hash-ref (mir-liveness-info-block-start lv) (mir-block-label b)))
  (define end (hash-ref (mir-liveness-info-block-end lv) (mir-block-label b)))
  (let loop ([p start] [s #f] [ranges '()])
    (cond
      [(= p end)
       (reverse (if s (cons (cons s (sub1 p)) ranges) ranges))]
      [(mir-live-at? key p lv)
       (loop (add1 p) (or s p) ranges)]
      [s
       (loop (add1 p) #f (cons (cons s (sub1 p)) ranges))]
      [else (loop (add1 p) #f ranges)])))

(define (merge-block-ranges c entries)
  (let loop ([es entries] [out '()] [prev-block #f] [prev-range #f])
    (cond
      [(null? es)
       (reverse (if prev-range (cons prev-range out) out))]
      [else
       (define b (caar es))
       (define r (cdar es))
       (cond
         [(and prev-range prev-block
               (not (eq? prev-block b))
               ;; 布局相邻 + CFG 边
               (let ([bs (mir-code-blocks c)])
                 (let loop2 ([xs bs])
                   (cond
                     [(or (null? xs) (null? (cdr xs))) #f]
                     [(eq? (mir-block-label (car xs)) (mir-block-label prev-block))
                      (eq? (mir-block-label (cadr xs)) (mir-block-label b))]
                     [else (loop2 (cdr xs))])))
               (memq (mir-block-label b) (mir-successors c prev-block)))
          (loop (cdr es) out b (cons (car prev-range) (cdr r)))]
         [else
          (loop (cdr es)
                (if prev-range (cons prev-range out) out)
                b r)])])))

(define (mir-live-ranges c lv)
  (define keys (make-hash))
  (for ([p (in-vector (mir-liveness-info-positions lv))])
    (define i (mir-position-instr p))
    (define-values (u d) (mir-instr-use-def i))
    (for ([x (in-list u)]) (when (mir-vreg? x) (hash-set! keys x #t)))
    (for ([x (in-list d)]) (when (mir-vreg? x) (hash-set! keys x #t))))
  ;; 也收集 live-in/out 中的 vreg（参数等）
  (for ([h (in-hash-values (mir-liveness-info-live-in lv))])
    (for ([x (in-hash-keys h)]) (when (mir-vreg? x) (hash-set! keys x #t))))
  (for ([h (in-hash-values (mir-liveness-info-live-out lv))])
    (for ([x (in-hash-keys h)]) (when (mir-vreg? x) (hash-set! keys x #t))))
  (for/hash ([v (in-hash-keys keys)])
    (define entries
      (append*
       (for/list ([b (in-list (mir-code-blocks c))])
         (for/list ([r (in-list (block-ranges v b lv))])
           (cons b r)))))
    (values v (merge-block-ranges c entries))))
