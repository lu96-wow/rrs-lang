#lang racket/base

;; RV64 control-transfer relaxation (phase 1 of the backend image flow).
;;
;; Emitters produce logical short control transfers:
;;   (beq target rs1 rs2)  [B-type, 4B, ±4 KiB]
;;   (jal zero target)     [JAL,    4B, ±1 MiB]
;; plus already-explicit long forms.  This pass chooses the final form:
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
;; slot need rechecking.  Each branch can promote at most twice.  Code with
;; explicit `align` items falls back to a slower measured-layout loop because
;; alignment padding can change when earlier sizes grow.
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

(define (code->slots code)
  (define out '())
  (for ([b (in-list (code-blocks code))])
    (for ([p (in-list (block-head b))])
      (set! out (cons (slot 'label p) out)))
    (for ([it (in-list (block-items b))])
      (set! out (cons (slot 'item it) out))))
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
;; branch records

(struct branch
  (slot-idx
   target
   level           ; b | branch-jal | branch-auipc | jal | jump-auipc
   original-level
   original-item
   cond rs1 rs2
   link base
   current-size)
  #:transparent
  #:mutable)

(define (classify-branch item slot-idx target scratch)
  (and (pair? item)
       (cond
         [(memq (car item) branch-mnemonics)
          (and (= (length item) 4)
               (let ([t (normalize-path (cadr item))])
                 (and t
                      (branch slot-idx t 'b 'b item
                              (car item) (caddr item) (cadddr item)
                              #f #f
                              (item-size target item)))))]
         [(eq? (car item) 'branch-jal)
          (and (= (length item) 5)
               (let ([t (normalize-path (list-ref item 4))])
                 (and t
                      (branch slot-idx t 'branch-jal 'branch-jal item
                              (cadr item) (caddr item) (cadddr item)
                              #f #f
                              (item-size target item)))))]
         [(eq? (car item) 'branch-auipc-jalr)
          (and (= (length item) 6)
               (let ([t (normalize-path (list-ref item 5))])
                 (and t
                      (branch slot-idx t 'branch-auipc 'branch-auipc item
                              (caddr item) (cadddr item) (list-ref item 4)
                              #f #f
                              (item-size target item)))))]
         [(eq? (car item) 'jal)
          (and (= (length item) 3)
               (let ([t (normalize-path (caddr item))])
                 (and t
                      (let* ([link (cadr item)]
                             [base (if (zero-register? link) scratch link)])
                        (branch slot-idx t 'jal 'jal item
                                #f #f #f link base
                                (item-size target item))))))]
         [(eq? (car item) 'j)
          (and (= (length item) 2)
               (let ([t (normalize-path (cadr item))])
                 (and t
                      (branch slot-idx t 'jal 'jal item
                              #f #f #f R-zero scratch
                              (item-size target item)))))]
         [(eq? (car item) 'jump-auipc-jalr)
          (and (= (length item) 4)
               (let ([t (normalize-path (cadddr item))])
                 (and t
                      (branch slot-idx t 'jump-auipc 'jump-auipc item
                              #f #f #f (cadr item) (caddr item)
                              (item-size target item)))))]
         [else #f])))

(define (next-level level)
  (case level
    [(b) 'branch-jal]
    [(branch-jal) 'branch-auipc]
    [(jal) 'jump-auipc]
    [else #f]))

(define (branch-form-for br level scratch)
  (case level
    [(b)
     (list (branch-cond br) (branch-target br)
           (branch-rs1 br) (branch-rs2 br))]
    [(branch-jal)
     (list 'branch-jal (branch-cond br) (branch-rs1 br) (branch-rs2 br)
           (branch-target br))]
    [(branch-auipc)
     (list 'branch-auipc-jalr scratch (branch-cond br)
           (branch-rs1 br) (branch-rs2 br) (branch-target br))]
    [(jal)
     (list 'jal (branch-link br) (branch-target br))]
    [(jump-auipc)
     (list 'jump-auipc-jalr (branch-link br) (branch-base br)
           (branch-target br))]
    [else (relax-error "unknown branch level: ~s" level)]))

(define (form-fits? level d xlen)
  (case level
    [(b) (fits-branch? d)]
    [(branch-jal) (fits-jal? (- d 4))]
    [(branch-auipc) (fits-auipc-pair? (- d 4) xlen)]
    [(jal) (fits-jal? d)]
    [(jump-auipc) (fits-auipc-pair? d xlen)]
    [else #f]))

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
    (define target-idx (hash-ref label-map (branch-target br) #f))
    (when target-idx
      ;; Distance between slot indices changes when any slot in
      ;; [min(src,tgt), max(src,tgt)-1] changes size.
      (define src (branch-slot-idx br))
      (define lo (min src target-idx))
      (define hi (sub1 (max src target-idx)))
      (insert! lo hi bid)))
  (values tree size))

(define (interval-query tree size idx)
  (let loop ([i (+ idx size)] [acc '()])
    (if (zero? i)
        acc
        (loop (quotient i 2)
              (append (vector-ref tree i) acc)))))

;; ---------------------------------------------------------------------------
;; fast fixed-size worklist path (no align in code)

(define (relax-code/fast target code scratch)
  (define slots (code->slots code))
  (define nslots (vector-length slots))
  (define sizes (make-vector nslots 0))
  (define label-map (make-hash))
  (define branch-rev '())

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
       (define br (classify-branch it i target scratch))
       (when br
         (set! branch-rev (cons br branch-rev)))]))

  (define branches (list->vector (reverse branch-rev)))
  (define xlen (target-xlen target))
  (define fw (make-fenwick sizes))
  (define-values (itree isize)
    (make-interval-index branches label-map nslots))
  (define overrides (make-vector nslots #f))

  (define (promote! br expanded!)
    (define target-idx (hash-ref label-map (branch-target br) #f))
    (when target-idx
      (let loop ()
        (define src-idx (branch-slot-idx br))
        (define d (- (fw-prefix fw target-idx) (fw-prefix fw src-idx)))
        (cond
          [(form-fits? (branch-level br) d xlen)
           (void)]
          [else
           (define next (next-level (branch-level br)))
           (unless next
             (relax-error
              "control transfer out of ±2 GiB range: slot ~a -> ~a offset ~a (~s)"
              src-idx (branch-target br) d
              (branch-original-item br)))
           (define new-form (branch-form-for br next scratch))
           (define new-size (item-size target new-form))
           (unless (and (exact-positive-integer? new-size)
                        (> new-size (branch-current-size br)))
             (relax-error "relaxation did not grow branch ~s: ~a -> ~a"
                          (branch-original-item br)
                          (branch-current-size br) new-size))
           (define delta (- new-size (branch-current-size br)))
           (set-branch-level! br next)
           (set-branch-current-size! br new-size)
           (fw-add! fw src-idx delta)
           (hash-set! expanded! src-idx #t)
           (vector-set! overrides src-idx
                        (if (eq? next (branch-original-level br))
                            #f
                            new-form))
           (loop)]))))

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

  (rebuild-code code overrides))

;; ---------------------------------------------------------------------------
;; measured-layout fallback (code containing explicit align items)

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

(define (rewrite-item/iterative item here positions xlen scratch)
  (and (pair? item)
       (cond
         [(memq (car item) branch-mnemonics)
          (define target (normalize-path (control-target item)))
          (define addr (and target (hash-ref positions target #f)))
          (define d (and addr (- addr here)))
          (cond
            [(not d) (values item #f)]
            [(fits-branch? d) (values item #f)]
            [else
             (values (list 'branch-jal (car item)
                           (caddr item) (cadddr item) target)
                     #t)])]
         [(eq? (car item) 'branch-jal)
          (define target (normalize-path (control-target item)))
          (define addr (and target (hash-ref positions target #f)))
          (define d (and addr (- addr here)))
          (cond
            [(not d) (values item #f)]
            [(fits-jal? (- d 4)) (values item #f)]
            [else
             (values (list 'branch-auipc-jalr scratch
                           (cadr item) (caddr item) (cadddr item) target)
                     #t)])]
         [(eq? (car item) 'branch-auipc-jalr)
          (define target (normalize-path (control-target item)))
          (define addr (and target (hash-ref positions target #f)))
          (define d (and addr (- addr here)))
          (cond
            [(not d) (values item #f)]
            [(fits-auipc-pair? (- d 4) xlen) (values item #f)]
            [else
             (relax-error
              "control transfer out of ±2 GiB range: ~s offset ~a" item d)])]
         [(eq? (car item) 'jal)
          (define target (normalize-path (caddr item)))
          (define addr (and target (hash-ref positions target #f)))
          (define d (and addr (- addr here)))
          (cond
            [(not d) (values item #f)]
            [(fits-jal? d) (values item #f)]
            [else
             (define link (cadr item))
             (define base (if (zero-register? link) scratch link))
             (values (list 'jump-auipc-jalr link base target) #t)])]
         [(eq? (car item) 'j)
          (define target (normalize-path (cadr item)))
          (define addr (and target (hash-ref positions target #f)))
          (define d (and addr (- addr here)))
          (cond
            [(not d) (values item #f)]
            [(fits-jal? d) (values item #f)]
            [else (values (list 'jump-auipc-jalr R-zero scratch target) #t)])]
         [(eq? (car item) 'jump-auipc-jalr)
          (define target (normalize-path (control-target item)))
          (define addr (and target (hash-ref positions target #f)))
          (define d (and addr (- addr here)))
          (cond
            [(not d) (values item #f)]
            [(fits-auipc-pair? d xlen) (values item #f)]
            [else
             (relax-error
              "control transfer out of ±2 GiB range: ~s offset ~a" item d)])]
         [else (values item #f)])))

(define (relax-code/iterative target code data-items layout-spec externs scratch)
  (define xlen (target-xlen target))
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
              (rewrite-item/iterative it here positions xlen scratch))
            (when ch? (set! changed? #t))
            new-it))
        (make-block (block-head b) items)))
    (define code* (make-code new-blocks (code-falls code)))
    (if changed?
        (loop code*)
        code*)))

;; ---------------------------------------------------------------------------
;; entry

(define (relax-code target code data-items layout-spec
                    [externs '()]
                    #:scratch [scratch (rv64-relax-scratch-register)])
  (unless (and (symbol? scratch) (not (zero-register? scratch)))
    (relax-error "invalid relax scratch register: ~s" scratch))
  (if (code-has-align? code)
      (relax-code/iterative target code data-items layout-spec externs scratch)
      (relax-code/fast target code scratch)))
