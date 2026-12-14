#lang racket/base

;; Materialize: core IR + liveness + allocation + spill-map + spill-plan ->
;; final core IR with no vregs.
;;
;; Two explicit entry points:
;; - `materialize-fun` is the main-flow stage: consumes an explicit spill-plan
;;   (register segments / boundary load-store) and keeps one cache state across
;;   linear block groups;
;; - `materialize-fallback-fun` is the no-plan per-use path, kept only as an
;;   explicit diagnostic/test entry.
;;
;; Operand roles come from `schema.rkt`; inserted load/store instructions use
;; physical registers only and never create new vregs.

(provide materialize-fun
         materialize-fallback-fun
         final-fun-no-vregs?)

(require racket/list
         racket/match
         "ir.rkt"
         "bitset.rkt"
         "schema.rkt"
         "cfg.rkt"
         "liveness.rkt"
         "allocate.rkt"
         "spill.rkt"
         "spill-plan.rkt"
         "registers.rkt")

(define (vector-set-default! v i x)
  (when (< i (vector-length v))
    (vector-set! v i x)))

(define (make-lookup n alist value-key)
  (define v (make-vector n #f))
  (for ([entry (in-list alist)])
    (vector-set-default! v (car entry) (value-key entry)))
  v)

(define (spilled-bits allocation n)
  (ids->bits n (allocation-spilled allocation)))

(define (initial-busy instr colors before after)
  (define busy (instr-literal-pregs instr))
  (for ([x (in-list (append (bits->ids before) (bits->ids after)))])
    (define c (vector-ref colors x))
    (when c (set! busy (cons c busy))))
  busy)

(define (choose-scratch busy)
  (define s (findf (lambda (r) (not (memq r busy))) spill-scratch-registers))
  (unless s
    (raise-arguments-error 'materialize
                           "no spill scratch left for instruction"
                           "busy" busy))
  s)

(define (slot-of! spill-slot v)
  (or (vector-ref spill-slot v)
      (raise-arguments-error 'materialize
                             "spilled vreg has no spill slot"
                             "vreg" v)))

(define (type-of! types v)
  (or (vector-ref types v)
      (raise-arguments-error 'materialize "vreg has no type" "vreg" v)))

;; ---------------------------------------------------------------------------
;; inline asm

(define (replace-asm-name x mapping)
  (cond
    [(symbol? x)
     (define p (assq x mapping))
     (if p (cdr p) x)]
    [(pair? x)
     (cons (replace-asm-name (car x) mapping)
           (replace-asm-name (cdr x) mapping))]
    [else x]))

(define (asm-colors bind colors)
  (filter values
          (for/list ([b (in-list bind)])
            (vector-ref colors (cadr b)))))

;; asm-name -> preg; spilled asm vregs get a scratch load before the asm and a
;; store after it.  Because all asm vregs interfere, each spilled one needs a
;; distinct scratch register.
(define (rewrite-asm instr colors types spilled spill-slot n before after)
  (define src (core-instr-src instr))
  (define bind (core-asm-bind instr))
  (define fixed (core-asm-fixed instr))
  (define effects (core-asm-effects instr))
  (define instrs (core-asm-instrs instr))
  (define busy0
    (append (initial-busy instr colors before after)
            (asm-colors bind colors)))
  (define-values (mapping pre post _busy)
    (for/fold ([mapping '()] [pre '()] [post '()] [busy busy0])
              ([b (in-list bind)])
      (define name (car b))
      (define id (cadr b))
      (define fp (assq id fixed))
      (define spilled? (bits-member? spilled id))
      (cond
        [fp
         (values (cons (cons name (cadr fp)) mapping) pre post busy)]
        [spilled?
         (define scratch (choose-scratch busy))
         (define ty (type-of! types id))
         (define sl (slot-of! spill-slot id))
         (values (cons (cons name scratch) mapping)
                 (append pre
                         (list (core-instr 'load src ty (core-p scratch)
                                           (core-s sl) (core-i 0))))
                 (append post
                         (list (core-instr 'store src ty (core-s sl) (core-i 0)
                                           (core-p scratch))))
                 (cons scratch busy))]
        [else
         (define c (vector-ref colors id))
         (unless c
           (raise-arguments-error 'materialize
                                  "asm vreg has no colour or spill slot"
                                  "vreg" id))
         (values (cons (cons name c) mapping) pre post busy)])))
  (define instrs*
    (for/list ([pair (in-list instrs)])
      (define datum (car pair))
      ;; never rename the mnemonic, only operand positions
      (list (cons (car datum) (replace-asm-name (cdr datum) mapping))
            (cadr pair))))
  (append pre
          (list (list 'asm src
                      (list 'effects effects)
                      (list 'instrs instrs*)))
          post))

;; The defining const of a rematerialized vreg is dropped: every use
;; re-materializes the operand instead.
(define (remat-def-const? instr remat)
  (and (eq? (core-instr-op instr) 'const)
       (let ([args (core-instr-args instr)])
         (and (pair? args)
              (core-operand-vreg? (car args))
              (vector-ref remat (core-operand-vreg-id (car args)))))))

;; Rewrite one instruction.  Returns (pre ... rewritten-instr post ...).
(define (rewrite-instr instr colors types spilled spill-slot remat n before after
                        [cache #f])
  (define op (core-instr-op instr))
  (cond
    [(eq? op 'asm)
     (rewrite-asm instr colors types spilled spill-slot n before after)]
    [(remat-def-const? instr remat)
     '()]
    [else
     (define src (core-instr-src instr))
     (define args (core-instr-args instr))
     (define nargs (length args))
     (define busy0 (initial-busy instr colors before after))
     (define-values (new-args pres posts busy)
       (for/fold ([args* '()] [pre '()] [post '()] [busy busy0])
                 ([arg (in-list args)] [pos (in-naturals)])
         (define role (instr-role op pos nargs))
         (define-values (arg* pre* post* busy*)
           (rewrite-arg op src arg role colors types spilled spill-slot remat n busy cache))
         (values (append args* (list arg*))
                 (append pre pre*)
                 (append post post*)
                 busy*)))
     (append pres
             (list (cons op (cons src new-args)))
             posts)]))

(define (rewrite-arg op src arg role colors types spilled spill-slot remat n busy
                     [cache #f])
  (define (spilled-vreg? id) (bits-member? spilled id))
  (cond
    [(not (core-operand-vreg? arg))
     (values arg '() '() busy)]
    [else
     (define v (core-operand-vreg-id arg))
     (define cached-preg (and cache (vector-ref cache v)))
     (define remat-op (vector-ref remat v))
     (define spilled? (spilled-vreg? v))
     (define color (vector-ref colors v))
     (cond
       [cached-preg
        (values (core-p cached-preg) '() '() busy)]
       [remat-op
        (case role
          [(value addr)
           (define scratch (choose-scratch busy))
           (values (core-p scratch)
                   (list (core-instr 'const src (core-p scratch) remat-op))
                   '()
                   (cons scratch busy))]
          [(mem-value)
           (values remat-op '() '() busy)]
          [else
           (raise-arguments-error 'materialize
                                  "rematerialized vreg appears as a destination"
                                  "op" op "role" role "arg" arg)])]
       [else
        (case role
          [(dst)
           (cond
             [spilled?
              (define scratch (choose-scratch busy))
              (define ty (type-of! types v))
              (define sl (slot-of! spill-slot v))
              (values (core-p scratch)
                      '()
                      (list (core-instr 'store src ty (core-s sl) (core-i 0)
                                        (core-p scratch)))
                      (cons scratch busy))]
             [color (values (core-p color) '() '() busy)]
             [else (raise-arguments-error 'materialize
                                          "dst vreg has no colour"
                                          "vreg" v)])]
          [(dst-mem)
           (cond
             [spilled?
              (define sl (slot-of! spill-slot v))
              (values (core-s sl) '() '() busy)]
             [color (values (core-p color) '() '() busy)]
             [else (raise-arguments-error 'materialize
                                          "dst-mem vreg has no colour"
                                          "vreg" v)])]
          [(value addr)
           (cond
             [spilled?
              (define scratch (choose-scratch busy))
              (define ty (type-of! types v))
              (define sl (slot-of! spill-slot v))
              (values (core-p scratch)
                      (list (core-instr 'load src ty (core-p scratch)
                                        (core-s sl) (core-i 0)))
                      '()
                      (cons scratch busy))]
             [color (values (core-p color) '() '() busy)]
             [else (raise-arguments-error 'materialize
                                          "value vreg has no colour"
                                          "vreg" v)])]
          [(mem-value)
           (cond
             [spilled?
              (define sl (slot-of! spill-slot v))
              (values (core-s sl) '() '() busy)]
             [color (values (core-p color) '() '() busy)]
             [else (raise-arguments-error 'materialize
                                          "mem-value vreg has no colour"
                                          "vreg" v)])]
          [else
           (raise-arguments-error 'materialize
                                  "vreg operand in non-value role"
                                  "op" op "role" role "arg" arg)])])]))

(define (rewrite-block fun live colors types spilled spill-slot remat n b)
  (define blk (list-ref (core-fun-blocks fun) b))
  (define chunks
    (fold-block-live
     fun live b '()
     (lambda (pos instr before after acc)
       (cons (rewrite-instr instr colors types spilled spill-slot remat n
                            before after)
             acc))))
  (define all (append* chunks))
  (unless (pair? all)
    (raise-arguments-error 'materialize "empty block" "block" b))
  (define term (last all))
  (define instrs (drop-right all 1))
  (make-core-block (core-block-label blk) instrs term (core-block-src blk)))

;; ---------------------------------------------------------------------------
;; planned materialization (spill-plan register segments)

(define (liveness-vectors fun live)
  (define cfg (live-info-cfg live))
  (define npos
    (for/fold ([m 0]) ([b (in-range (cfg-nblocks cfg))])
      (max m (cfg-block-end cfg b))))
  (define before-v (make-vector npos #f))
  (define after-v (make-vector npos #f))
  (for ([b (in-range (cfg-nblocks cfg))])
    (fold-block-live
     fun live b (void)
     (lambda (pos instr before after acc)
       (vector-set! before-v pos before)
       (vector-set! after-v pos after)
       acc)))
  (values before-v after-v))

(define (plan-start-end-maps plan)
  (define starts (make-hash))
  (define ends (make-hash))
  (for ([row (in-list (spill-plan-segments plan))])
    (define v (car row))
    (for ([seg (in-list (cadr row))])
      (match-define (list first last preg load? store?) seg)
      (define entry (list v first last preg load? store?))
      (hash-set! starts first (cons entry (hash-ref starts first '())))
      (hash-set! ends last (cons entry (hash-ref ends last '())))))
  (values starts ends))

(define (rewrite-block-planned fun live b colors types spilled spill-slot remat n
                               before-v after-v starts ends block-end cache)
  (define cfg (live-info-cfg live))
  (define blk (list-ref (core-fun-blocks fun) b))
  (define first (cfg-block-first cfg b))
  (define chunks '())
  (for ([instr (in-list (core-block-instrs+term blk))]
        [pos (in-naturals first)])
    (define src (core-instr-src instr))
    (define term? (= pos (sub1 block-end)))
    (define starts-here
      (sort (hash-ref starts pos '()) < #:key car))
    (define ends-here
      (sort (hash-ref ends pos '()) < #:key car))
    ;; activate segments starting here, emitting initial loads before instr
    (define load-insns
      (append*
       (for/list ([entry (in-list starts-here)])
         (match-define (list v _first _last preg load? _store?) entry)
         (vector-set! cache v preg)
         (if load?
             (let* ([ty (type-of! types v)]
                    [sl (slot-of! spill-slot v)])
               (list (core-instr 'load src ty (core-p preg)
                                 (core-s sl) (core-i 0))))
             '()))))
    (define rw (rewrite-instr instr colors types spilled spill-slot remat n
                              (vector-ref before-v pos)
                              (vector-ref after-v pos)
                              cache))
    ;; deactivate segments ending here, emitting stores (before terminator
    ;; because a terminator leaves the block immediately)
    (define store-insns
      (append*
       (for/list ([entry (in-list ends-here)])
         (match-define (list v _first _last preg _load? store?) entry)
         (vector-set! cache v #f)
         (if store?
             (let* ([ty (type-of! types v)]
                    [sl (slot-of! spill-slot v)])
               (list (core-instr 'store src ty (core-s sl) (core-i 0)
                                 (core-p preg))))
             '()))))
    (define chunk
      (if term?
          (append load-insns (drop-right rw 1) store-insns (list (last rw)))
          (append load-insns rw store-insns)))
    (set! chunks (cons chunk chunks)))
  (define all (append* (reverse chunks)))
  (unless (pair? all)
    (raise-arguments-error 'materialize "empty block" "block" b))
  (define term (last all))
  (define instrs (drop-right all 1))
  (values (make-core-block (core-block-label blk) instrs term (core-block-src blk))
          cache))

(define (prepare-materialize fun allocation spill-map)
  (define n (core-fun-nvregs fun))
  (define colors (make-lookup n (allocation-colors allocation) cadr))
  (define types
    (let ([v (make-vector n #f)])
      (for ([vr (in-list (core-fun-vregs fun))])
        (vector-set! v (core-vreg-id vr) (core-vreg-type vr)))
      v))
  (define spilled (spilled-bits allocation n))
  (define spill-slot
    (let ([v (make-vector n #f)])
      (for ([entry (in-list (spill-map-slots spill-map))])
        (vector-set! v (car entry) (core-slot-id (cadr entry))))
      v))
  (define remat
    (let ([v (make-vector n #f)])
      (for ([entry (in-list (spill-map-remat spill-map))])
        (vector-set! v (car entry) (cadr entry)))
      v))
  (values n colors types spilled spill-slot remat))

;; Main flow: materialize uses an explicit spill-plan.
(define (materialize-fun fun live allocation spill-map plan)
  (define-values (n colors types spilled spill-slot remat)
    (prepare-materialize fun allocation spill-map))
  (define-values (before-v after-v) (liveness-vectors fun live))
  (define-values (starts ends) (plan-start-end-maps plan))
  (define cfg (live-info-cfg live))
  (define-values (blocks _cache)
    (for/fold ([acc '()] [cache (make-vector n #f)])
              ([b (in-range (length (core-fun-blocks fun)))])
      (define-values (blk cache*)
        (rewrite-block-planned fun live b colors types spilled spill-slot
                               remat n before-v after-v starts ends
                               (cfg-block-end cfg b) cache))
      (values (cons blk acc) cache*)))
  (define with-slots (append-spill-slots fun spill-map))
  (core-fun-with-blocks (core-fun-with-vregs with-slots '())
                        (reverse blocks)))

;; Explicit no-spill-plan path: per-use load/store using spill scratch only.
;; Kept as a separate stage entry for unit tests / diagnostic fallback; the
;; main pipeline always calls `materialize-fun`.
(define (materialize-fallback-fun fun live allocation spill-map)
  (define-values (n colors types spilled spill-slot remat)
    (prepare-materialize fun allocation spill-map))
  (define blocks
    (for/list ([b (in-range (length (core-fun-blocks fun)))])
      (rewrite-block fun live colors types spilled spill-slot remat n b)))
  (define with-slots (append-spill-slots fun spill-map))
  (core-fun-with-blocks (core-fun-with-vregs with-slots '()) blocks))

(define (final-fun-no-vregs? fun)
  (and (null? (core-fun-vregs fun))
       (for/and ([instr (in-list (core-fun-instrs fun))])
         (for/and ([arg (in-list (core-instr-args instr))])
           (not (core-operand-vreg? arg))))))
