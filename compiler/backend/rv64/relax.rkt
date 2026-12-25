#lang racket/base

;; RV64 control-transfer relaxation (phase 1 of the backend image flow).
;;
;; Emitters produce logical short control transfers:
;;   (beq target rs1 rs2)  [B-type, 4B, ±4 KiB]
;;   (jal zero target)     [JAL,    4B, ±1 MiB]
;; plus already-explicit long forms.  This pass sits after `validate` and before
;; `layout/check/bind-labels/encode`, and chooses the final form:
;;
;;   B-type ±4 KiB -> branch-jal ±1 MiB -> branch-auipc-jalr ±2 GiB
;;   jal x0 ±1 MiB -> jump-auipc-jalr ±2 GiB
;;   anything beyond ±2 GiB is a hard error (never silently truncated).
;;
;; RISC-V instruction lengths are fixed, so the normal path does not need a
;; full layout/layout-check fixed-point loop.  We lay out the code stream once
;; as fixed-size slots in a Fenwick tree, record each branch's static
;; source..target dependency interval in a point-query segment tree, and run a
;; monotone worklist: promoting a branch only increases slot sizes between its
;; endpoints, so only branches whose dependency interval contains a promoted
;; slot need rechecking.  Each branch can promote at most twice.
;;
;; Fast-path preconditions: all code targets resolve to labels in this code
;; stream (no externs/data anchors/undefined labels), the code is laid out as
;; one contiguous stream in source order, and there are no explicit `align`
;; items.  Anything else falls back to the measured-layout iterative path,
;; which lets the external layout pass resolve anchors/padding and handles
;; external symbol addresses.
;;
;; Scratch: long forms use the target profile's reserved relax scratch
;; (target.rkt), which register allocation excludes.  No emitter scratch or
;; live value can be clobbered at any site.

(provide relax-code)

(require racket/list
         racket/vector
         "target.rkt"
         "../../../refs/racket-s-compiler/riscv/riscv-compiler/api.rkt")

(define (relax-error fmt . args)
  (apply error 'rv64-relax fmt args))

(define branch-mnemonics '(beq bne blt bge bltu bgeu))

;; ---------------------------------------------------------------------------
;; code slot view

(struct slot (kind payload) #:transparent) ; kind = label | item

(define (item->slot it)
  ;; A label left inside block items is still an anchor for branch distances.
  (if (label-form? it)
      (slot 'label (label-path it))
      (slot 'item it)))

(define (code->slots code)
  (define out '())
  (for ([b (in-list (code-blocks code))])
    (for ([p (in-list (block-head b))])
      (set! out (cons (slot 'label p) out)))
    (for ([it (in-list (block-items b))])
      (set! out (cons (item->slot it) out))))
  (list->vector (reverse out)))

(define (code-has-align? code)
  (for/or ([b (in-list (code-blocks code))])
    (for/or ([it (in-list (block-items b))])
      (and (pair? it) (eq? (car it) 'align)))))

(define (rebuild-code code overrides)
  (define idx 0)
  (define new-blocks
    (for/list ([b (in-list (code-blocks code))])
      (set! idx (+ idx (length (block-head b))))
      (define items
        (for/list ([it (in-list (block-items b))])
          (define o (vector-ref overrides idx))
          (set! idx (add1 idx))
          (or o it)))
      (make-block (block-head b) items)))
  (make-code new-blocks (code-falls code)))

;; ---------------------------------------------------------------------------
;; Canonical control-transfer view + form selection

;; level:
;;   b            native short conditional branch (4B)
;;   branch-jal   inverse branch + jal              (8B)
;;   branch-auipc inverse branch + auipc + jalr     (12B)
;;   jal          native short jal                   (4B)
;;   jump-auipc   auipc + jalr                       (8B)
(struct control
  (target level cond rs1 rs2 link base)
  #:transparent)

;; Classify a relaxable control item, filling the scratch/base register that a
;; later promotion would need.  Unsupported control forms (for example
;; compressed branches) return #f and are left to the external check pass.
(define (classify-control item scratch)
  (and (pair? item)
       (cond
         [(memq (car item) branch-mnemonics)
          (and (= (length item) 4)
               (let ([target (normalize-path (cadr item))])
                 (and target
                      (control target 'b (car item)
                               (caddr item) (cadddr item)
                               #f #f))))]
         [(eq? (car item) 'branch-jal)
          (and (= (length item) 5)
               (let ([target (normalize-path (list-ref item 4))])
                 (and target
                      (control target 'branch-jal (cadr item)
                               (caddr item) (cadddr item)
                               #f #f))))]
         [(eq? (car item) 'branch-auipc-jalr)
          (and (= (length item) 6)
               (let ([target (normalize-path (list-ref item 5))])
                 (and target
                      (control target 'branch-auipc (caddr item)
                               (cadddr item) (list-ref item 4)
                               #f #f))))]
         [(eq? (car item) 'jal)
          (and (= (length item) 3)
               (let ([target (normalize-path (caddr item))])
                 (and target
                      (let* ([link (cadr item)]
                             [base (if (zero-register? link) scratch link)])
                        (control target 'jal #f #f #f link base)))))]
         [(eq? (car item) 'j)
          (and (= (length item) 2)
               (let ([target (normalize-path (cadr item))])
                 (and target
                      (control target 'jal #f #f #f R-zero scratch))))]
         [(eq? (car item) 'jump-auipc-jalr)
          (and (= (length item) 4)
               (let ([target (normalize-path (cadddr item))])
                 (and target
                      (control target 'jump-auipc #f #f #f
                               (cadr item) (caddr item)))))]
         [else #f])))

(define (next-level level)
  (case level
    [(b) 'branch-jal]
    [(branch-jal) 'branch-auipc]
    [(jal) 'jump-auipc]
    [else #f]))

;; Materialize the item for a chosen level.  Only called when promoting past
;; the original form, so conditional/unconditional operands always exist.
(define (control->item ctrl level scratch)
  (case level
    [(b)
     (list (control-cond ctrl) (control-target ctrl)
           (control-rs1 ctrl) (control-rs2 ctrl))]
    [(branch-jal)
     (list 'branch-jal (control-cond ctrl)
           (control-rs1 ctrl) (control-rs2 ctrl)
           (control-target ctrl))]
    [(branch-auipc)
     (list 'branch-auipc-jalr scratch (control-cond ctrl)
           (control-rs1 ctrl) (control-rs2 ctrl)
           (control-target ctrl))]
    [(jal)
     (list 'jal (control-link ctrl) (control-target ctrl))]
    [(jump-auipc)
     (list 'jump-auipc-jalr (control-link ctrl)
           (control-base ctrl) (control-target ctrl))]
    [else (relax-error "unknown branch level: ~s" level)]))

;; At `level`, does a control transfer with byte delta `d` from the item start
;; fit?  `branch-jal`/`branch-auipc` start with a 4-byte inverse branch, so the
;; actual jump lands 4 bytes later.
(define branch-jump-offset 4)

(define (level-fits? level d word-size)
  (case level
    [(b) (fits-branch? d)]
    [(branch-jal) (fits-jal? (- d branch-jump-offset))]
    [(branch-auipc) (fits-auipc-pair? (- d branch-jump-offset) word-size)]
    [(jal) (fits-jal? d)]
    [(jump-auipc) (fits-auipc-pair? d word-size)]
    [else #f]))

;; ---------------------------------------------------------------------------
;; fast-path branch state

;; Mutable relaxation state for one control item in the fast path.
(struct branch-state
  (slot-idx control original-item level current-size)
  #:transparent
  #:mutable)

;; ---------------------------------------------------------------------------
;; Fenwick tree + static interval point-query tree

(struct fenwick (tree n))

(define (make-fenwick sizes)
  (define n (vector-length sizes))
  (define fw (fenwick (make-vector (add1 n) 0) n))
  (for ([sz (in-vector sizes)] [i (in-naturals)])
    (fw-add! fw i sz))
  fw)

(define (fw-add! fw idx delta)
  (define n (fenwick-n fw))
  (define tree (fenwick-tree fw))
  (let loop ([i (add1 idx)])
    (when (<= i n)
      (vector-set! tree i (+ (vector-ref tree i) delta))
      (loop (+ i (bitwise-and i (- i)))))))

;; Sum of sizes in slots [0, end).
(define (fw-prefix fw end)
  (define tree (fenwick-tree fw))
  (let loop ([i end] [acc 0])
    (if (zero? i)
        acc
        (loop (bitwise-and i (sub1 i))
              (+ acc (vector-ref tree i))))))

(define (power-of-two-at-least n)
  (let loop ([v 1]) (if (>= v n) v (loop (* 2 v)))))

;; Point-query segment tree over slot indices.  A branch is stored on the
;; canonical cover of [lo, hi] where [lo, hi] is the span whose slot sizes
;; change the branch's source..target distance.
(define (make-interval-index branches label-map nslots)
  (define size (power-of-two-at-least (max 1 nslots)))
  (define tree (make-vector (* 2 size) '()))
  (define (insert! lo hi bid)
    (when (<= lo hi)
      (let loop ([l (+ lo size)] [r (+ hi size)])
        (when (<= l r)
          (define l* (if (odd? l)
                         (begin
                           (vector-set! tree l (cons bid (vector-ref tree l)))
                           (add1 l))
                         l))
          (define r* (if (even? r)
                         (begin
                           (vector-set! tree r (cons bid (vector-ref tree r)))
                           (sub1 r))
                         r))
          (loop (quotient l* 2) (quotient r* 2))))))
  (for ([br (in-vector branches)] [bid (in-naturals)])
    (define target-idx
      (hash-ref label-map (control-target (branch-state-control br))))
    (define src (branch-state-slot-idx br))
    (define lo (min src target-idx))
    (define hi (sub1 (max src target-idx)))
    (insert! lo hi bid))
  (values tree size))

(define (interval-query tree size idx)
  (let loop ([i (+ idx size)] [acc '()])
    (if (zero? i)
        acc
        (loop (quotient i 2)
              (append (vector-ref tree i) acc)))))

;; ---------------------------------------------------------------------------
;; fast fixed-size worklist path (no align, all targets local)

(define (relax-code/fast target code scratch)
  (define slots (code->slots code))
  (define nslots (vector-length slots))
  (define sizes (make-vector nslots 0))
  (define label-map (make-hash))
  (define branch-state-list '())

  (for ([s (in-vector slots)] [i (in-naturals)])
    (case (slot-kind s)
      [(label)
       (hash-set! label-map (slot-payload s) i)
       (vector-set! sizes i 0)]
      [(item)
       (define it (slot-payload s))
       (define sz (item-size target it))
       (unless (exact-nonnegative-integer? sz)
         (relax-error "cannot determine fixed item size for ~s" it))
       (vector-set! sizes i sz)
       (define ctrl (classify-control it scratch))
       (when ctrl
         (set! branch-state-list
               (cons (branch-state i ctrl it (control-level ctrl) sz)
                     branch-state-list)))]))

  ;; If any target is not a label in this code stream (external symbol, data
  ;; anchor, or undefined), the measured-layout path must resolve it.
  (define unresolved-target?
    (for/or ([br (in-list branch-state-list)])
      (not (hash-ref label-map (control-target (branch-state-control br)) #f))))
  (if unresolved-target?
      #f
      (let ()
        (define branches (list->vector (reverse branch-state-list)))
        ;; target-xlen is the riscv-help word-size tag ('rv64 / 'rv32).
        (define word-size (target-xlen target))
        (define fw (make-fenwick sizes))
        (define-values (itree isize)
          (make-interval-index branches label-map nslots))
        (define overrides (make-vector nslots #f))

        (define (promote! br expanded!)
          (define ctrl (branch-state-control br))
          (define target-idx (hash-ref label-map (control-target ctrl)))
          (let loop ()
            (define src-idx (branch-state-slot-idx br))
            (define d (- (fw-prefix fw target-idx) (fw-prefix fw src-idx)))
            (cond
              [(level-fits? (branch-state-level br) d word-size)
               (void)]
              [else
               (define next (next-level (branch-state-level br)))
               (unless next
                 (relax-error
                  "control transfer out of ±2 GiB range: slot ~a -> ~a offset ~a (~s)"
                  src-idx (control-target ctrl) d
                  (branch-state-original-item br)))
               (define new-form (control->item ctrl next scratch))
               (define new-size (item-size target new-form))
               (unless (and (exact-positive-integer? new-size)
                            (> new-size (branch-state-current-size br)))
                 (relax-error "relaxation did not grow branch ~s: ~a -> ~a"
                              (branch-state-original-item br)
                              (branch-state-current-size br) new-size))
               (define delta (- new-size (branch-state-current-size br)))
               (set-branch-state-level! br next)
               (set-branch-state-current-size! br new-size)
               (fw-add! fw src-idx delta)
               (hash-set! expanded! src-idx #t)
               (vector-set! overrides src-idx new-form)
               (loop)])))

        ;; Initial pass checks every branch under the initial all-short layout.
        (define initial-expanded (make-hash))
        (for ([br (in-vector branches)])
          (promote! br initial-expanded))

        ;; Monotone worklist: only intervals containing a grown slot can overflow.
        (let loop ([expanded initial-expanded])
          (when (positive? (hash-count expanded))
            (define dirty (make-hash))
            (for ([idx (in-hash-keys expanded)])
              (for ([bid (in-list (interval-query itree isize idx))])
                (hash-set! dirty bid #t)))
            (define next-expanded (make-hash))
            (for ([bid (in-hash-keys dirty)])
              (promote! (vector-ref branches bid) next-expanded))
            (loop next-expanded)))

        (rebuild-code code overrides))))

;; ---------------------------------------------------------------------------
;; measured-layout fallback (align items or non-local targets)

;; Mirror check/check.rkt's position table: defined anchors + linked externs.
(define (layout-positions measured)
  (define start-of
    (for/hash ([seg (in-list (layout-segments measured))])
      (values (segment-field seg 'name) (segment-field seg 'start))))
  (define h (make-hash))
  (for ([a (in-list (layout-anchors measured))])
    (define path (cadr a))
    (define seg (caddr a))
    (define off (cadddr a))
    (define start
      (hash-ref start-of seg
                (lambda ()
                  (relax-error "anchor ~s refers to unknown segment ~a" path seg))))
    (hash-set! h path (+ start off)))
  (for ([row (in-list (or (layout-externs measured) '()))])
    (define addr (caddr row))
    (when addr
      (hash-set! h (cadr row) addr)))
  h)

;; Rewrite one item from a measured layout: keep a fitting form unchanged,
;; otherwise promote by exactly one level so the next layout sees the growth.
(define (rewrite-item/iterative item here positions word-size scratch)
  (define ctrl (classify-control item scratch))
  (if (not ctrl)
      (values item #f)
      (let* ([target (control-target ctrl)]
             [addr (hash-ref positions target #f)]
             [d (and addr (- addr here))])
        (cond
          [(not d) (values item #f)]
          [(level-fits? (control-level ctrl) d word-size)
           (values item #f)]
          [else
           (define next (next-level (control-level ctrl)))
           (unless next
             (relax-error
              "control transfer out of ±2 GiB range: ~s offset ~a" item d))
           (values (control->item ctrl next scratch) #t)]))))

(define (relax-code/iterative target code data-items layout-spec externs scratch)
  (define word-size (target-xlen target))
  (let loop ([code code])
    (define measured (layout-program target code data-items layout-spec externs))
    (define positions (layout-positions measured))
    (define code-seg
      (for/first ([seg (in-list (layout-segments measured))]
                  #:when (eq? (segment-field seg 'kind) 'code))
        seg))
    (unless code-seg
      (relax-error "layout has no code segment"))
    (define entries (list->vector (segment-items code-seg)))
    (define seg-start (segment-field code-seg 'start))
    (define idx 0)
    (define changed? #f)
    (define new-blocks
      (for/list ([b (in-list (code-blocks code))])
        (for ([_p (in-list (block-head b))])
          (set! idx (add1 idx)))
        (define items
          (for/list ([it (in-list (block-items b))])
            (when (>= idx (vector-length entries))
              (relax-error "code item count exceeds layout entries"))
            (define entry (vector-ref entries idx))
            (set! idx (add1 idx))
            (define here (+ seg-start (cadr entry)))
            (define-values (new-it ch?)
              (rewrite-item/iterative it here positions word-size scratch))
            (when ch? (set! changed? #t))
            new-it))
        (make-block (block-head b) items)))
    (define code* (make-code new-blocks (code-falls code)))
    (if changed?
        (loop code*)
        code*)))

;; ---------------------------------------------------------------------------
;; entry

;; `externs` uses the same row format as layout-program:
;;   ((symbol <chain> <addr-or-#f>) ...)
(define (relax-code target code data-items layout-spec
                    [externs '()]
                    #:scratch [scratch (rv64-relax-scratch-register)])
  (unless (and (symbol? scratch) (not (zero-register? scratch)))
    (relax-error "invalid relax scratch register: ~s" scratch))
  (define fast
    (and (not (code-has-align? code))
         (relax-code/fast target code scratch)))
  (if fast
      fast
      (relax-code/iterative target code data-items layout-spec externs scratch)))
