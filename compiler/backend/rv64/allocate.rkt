#lang racket/base

;; Pre-RA liveness and home allocation for pcode.
;;
;; The emitter has already expanded each LIR operation into concrete physical
;; instructions and fixed-size home accesses:
;;
;;   (phome-load  pv scratch)   ; read pv's home
;;   (phome-store pv scratch)   ; write pv's home
;;
;; Values are therefore allocated *storage homes* rather than instruction
;; operands: a colored pvreg gets a register home, an uncolored pvreg gets a
;; frame-slot home.  Lowering later expands each home access into one fixed-size
;; instruction, so changing a home between register and slot never changes code
;; layout.
;;
;; Relaxation creates fresh pvregs for long-branch scratch/base registers.  They
;; are local (live only at their control item) and are marked unspillable by
;; this pass.  They are colored first as ordinary virtual registers; under high
;; pressure non-scratch values are spilled to slots instead.  There is no
;; reserved physical scratch register.

(provide
 (struct-out pcode-liveness)
 (struct-out pcode-safepoint-site)
 (struct-out pcode-allocation)
 pcode-available-registers
 analyze-pcode-liveness
 allocate-pcode-homes
 pcode-allocation-home-map
 pcode-liveness-item-live-in
 pcode-liveness-item-live-out
 pcode-liveness-node-item
 pcode-liveness-node-block-index
 pcode-liveness-node-item-index
 pcode-liveness-label-node-for)

(require racket/list
         racket/set
         racket/vector
         "../../../refs/racket-s-compiler/riscv/riscv-compiler/api.rkt"
         "../../abi/api.rkt"
         "target.rkt"
         "ir.rkt")

;; ---------------------------------------------------------------------------
;; bitset helpers local to this module (pvreg indices are dense per code unit)

(define (bs-add b i) (bitwise-ior b (arithmetic-shift 1 i)))
(define (bs-member? b i)
  (and (exact-nonnegative-integer? i)
       (not (zero? (bitwise-and b (arithmetic-shift 1 i))))))
(define (bs-members b)
  (for/list ([i (in-range (integer-length b))]
             #:when (bs-member? b i))
    i))
(define (bs-count b)
  (let loop ([x b] [n 0])
    (if (zero? x) n (loop (bitwise-and x (sub1 x)) (add1 n)))))

;; ---------------------------------------------------------------------------
;; available registers

;; The new contract has no reserved relaxation scratch: only emitter template
;; scratch and fixed ABI roles are excluded.  R-t5 is intentionally allocatable.
(define (pcode-available-registers)
  (for/list ([r (in-list riscv64-scratch-registers)]
             #:unless (memq r rv64-emitter-scratch-registers))
    r))

;; ---------------------------------------------------------------------------
;; flattened pcode CFG and liveness

;; One explicit pcode safepoint site: the live pvregs are derived from
;; relaxed-pcode liveness at the psafepoint node.
(struct pcode-safepoint-site (site-id kind pvregs node) #:transparent)

;; items: vector of pitem (block labels are separate; item labels are items)
;; node-block-index/node-item-index: vectors locating each flattened item
(struct pcode-liveness
  (items
   node-blocks
   node-items
   pvregs                 ; vector of pvreg in deterministic first-use order
   pvreg-index            ; hash pvreg -> dense index
   successors             ; vector node -> list node indices
   live-in-vectors        ; vector bitset
   live-out-vectors       ; vector bitset
   label-node             ; hash normalized label path -> node index
   home-pvregs            ; set of pvregs accessed via phome-load/store/addr
   control-pvregs         ; set of pvregs used as long-branch scratch/base
   barrier-pvregs         ; pvregs live across pcall*/psafepoint barriers (must-slot)
   addr-pvregs            ; pvregs whose slot address is taken (must-slot)
   safepoint-sites)       ; hash site-id -> pcode-safepoint-site
  #:transparent)

(define (pcode-liveness-node-item lv node)
  (vector-ref (pcode-liveness-items lv) node))
(define (pcode-liveness-item-live-in lv node)
  (vector-ref (pcode-liveness-live-in-vectors lv) node))
(define (pcode-liveness-item-live-out lv node)
  (vector-ref (pcode-liveness-live-out-vectors lv) node))
(define (pcode-liveness-node-block-index lv node)
  (vector-ref (pcode-liveness-node-blocks lv) node))
(define (pcode-liveness-node-item-index lv node)
  (vector-ref (pcode-liveness-node-items lv) node))

(define (pcode-liveness-label-node-for lv path)
  (hash-ref (pcode-liveness-label-node lv) (normalize-path path) #f))

(define (item-home-uses-defs it)
  ;; Global value liveness only sees home accesses.  Control scratch pvregs are
  ;; item-local and handled separately when constructing interference.
  (cond
    [(phome-load? it) (values (list (phome-load-vreg it)) '())]
    [(phome-store? it) (values '() (list (phome-store-vreg it)))]
    [(phome-addr? it) (values (list (phome-addr-vreg it)) '())]
    [else (values '() '())]))

(define (item-local-pvregs it)
  (if (pitem-control? it)
      (filter pvreg? (pitem-pvregs it))
      '()))

(define (flatten-pcode code)
  (define items '())
  (define blocks-idx '())
  (define item-idx '())
  (define label-node (make-hash))
  (for ([b (in-list (pcode-blocks code))] [bi (in-naturals)])
    (define block-start (length items))
    ;; Block-head labels denote the address of the block's first item (or the
    ;; next block's first item when this block is empty).
    (for ([lbl (in-list (pblock-labels b))])
      (hash-set! label-node (normalize-path lbl) block-start))
    (for ([it (in-list (pblock-items b))] [ii (in-naturals)])
      (define node (length items))
      (when (plabel? it)
        (hash-set! label-node (normalize-path (plabel-path it)) node))
      (set! items (cons it items))
      (set! blocks-idx (cons bi blocks-idx))
      (set! item-idx (cons ii item-idx))))
  ;; For an empty final/empty block label mapped to end-of-code, clamp later.
  (values (list->vector (reverse items))
          (list->vector (reverse blocks-idx))
          (list->vector (reverse item-idx))
          label-node))

(define (build-successors items label-node)
  (define n (vector-length items))
  (define successors (make-vector n '()))
  (define (next-node i) (and (< (add1 i) n) (add1 i)))
  (define (label-successor path what item)
    (define p (normalize-path path))
    (unless p
      (error 'rv64-backend "invalid ~a label ~s in item ~s" what path item))
    (define node (hash-ref label-node p #f))
    (cond
      [(and node (< node n)) (list node)]
      [(eq? what 'continuation)
       (error 'rv64-backend
              "missing ~a label ~s for item ~s" what path item)]
      [else '()]))
  (define (continuation-successor it)
    (define raw (pcontinuation-path it))
    (cond
      [(not raw)
       (if (pcall-like? it)
           (error 'rv64-backend
                  "call item is missing its return continuation label: ~s" it)
           '())]
      [else (label-successor raw 'continuation it)]))
  (for ([it (in-vector items)] [i (in-naturals)])
    (define nxt (next-node i))
    (define (with-fallthrough target-succ)
      (append target-succ (if nxt (list nxt) '())))
    (define succs
      (cond
        [(pbranch? it)
         (with-fallthrough (label-successor (pbranch-target it) 'branch it))]
        [(pbranch-jal? it)
         (with-fallthrough (label-successor (pbranch-jal-target it) 'branch it))]
        [(pbranch-auipc? it)
         (with-fallthrough (label-successor (pbranch-auipc-target it) 'branch it))]
        [(pjump? it)
         (label-successor (pjump-target it) 'jump-target it)]
        [(pjump-auipc? it)
         (label-successor (pjump-auipc-target it) 'jump-target it)]
        [(pjump-indirect? it)
         (continuation-successor it)]
        [(pcall? it)
         (append (label-successor (pcall-target it) 'call-target it)
                 (continuation-successor it))]
        [(pcall-auipc? it)
         (append (label-successor (pcall-auipc-target it) 'call-target it)
                 (continuation-successor it))]
        [(pcall-indirect? it)
         (continuation-successor it)]
        [(psafepoint? it)
         (if nxt (list nxt) '())]
        [(pinstr? it)
         (if (and (falls-through? (pinstr-item it)) nxt)
             (list nxt)
             '())]
        [else
         (if nxt (list nxt) '())]))
    (vector-set! successors i (remove-duplicates succs)))
  successors)

(define (analyze-pcode-liveness code)
  (unless (pcode? code)
    (error 'rv64-backend "expected pcode, got ~s" code))
  (define-values (items blocks-idx item-idx raw-label-node)
    (flatten-pcode code))
  (define n (vector-length items))
  ;; Clamp block labels that point at end-of-code to no node.
  (define label-node
    (for/hash ([(k v) (in-hash raw-label-node)])
      (values k (and (< v n) v))))
  (define successors (build-successors items label-node))

  ;; Collect pvregs in deterministic first-encounter order.
  (define pv-index (make-hash))
  (define pv-list '())
  (define (note-pv! pv)
    (unless (hash-has-key? pv-index pv)
      (define idx (length pv-list))
      (hash-set! pv-index pv idx)
      (set! pv-list (cons pv pv-list))))
  (define home-pvregs
    (for/fold ([acc '()]) ([it (in-vector items)])
      (define-values (u d) (item-home-uses-defs it))
      (for/fold ([acc* acc]) ([pv (in-list (append u d))])
        (note-pv! pv)
        (set-add-pv acc* pv))))
  (define addr-pvregs
    (for/fold ([acc '()]) ([it (in-vector items)])
      (if (phome-addr? it)
          (let ([pv (phome-addr-vreg it)])
            (note-pv! pv)
            (set-add-pv acc pv))
          acc)))
  (define control-pvregs
    (for/fold ([acc '()]) ([it (in-vector items)])
      (for/fold ([acc* acc]) ([pv (in-list (item-local-pvregs it))])
        (note-pv! pv)
        (set-add-pv acc* pv))))
  (define pvregs (list->vector (reverse pv-list)))
  (define npv (vector-length pvregs))

  ;; Uses/defs bitsets per node, excluding item-local scratch pvregs.
  (define uses (make-vector n 0))
  (define defs (make-vector n 0))
  (for ([it (in-vector items)] [i (in-naturals)])
    (define-values (u d) (item-home-uses-defs it))
    (vector-set! uses i
                 (for/fold ([b 0]) ([pv (in-list u)])
                   (bs-add b (hash-ref pv-index pv))))
    (vector-set! defs i
                 (for/fold ([b 0]) ([pv (in-list d)])
                   (bs-add b (hash-ref pv-index pv)))))

  ;; Iterative backward liveness fixpoint.  Bitset = pvreg index.
  (define live-in (make-vector n 0))
  (define live-out (make-vector n 0))
  (let loop ()
    (define changed? #f)
    (for ([i (in-range (sub1 n) -1 -1)])
      (define out (for/fold ([acc 0]) ([s (in-list (vector-ref successors i))])
                    (bitwise-ior acc (vector-ref live-in s))))
      (define in (bitwise-ior (vector-ref uses i)
                              (bitwise-and out (bitwise-not (vector-ref defs i)))))
      (unless (= out (vector-ref live-out i))
        (vector-set! live-out i out)
        (set! changed? #t))
      (unless (= in (vector-ref live-in i))
        (vector-set! live-in i in)
        (set! changed? #t)))
    (when changed? (loop)))

  ;; Barrier-live pvregs are derived from pcode liveness itself; they are never
  ;; supplied by the language emitter.  Any value live across a pcall* or
  ;; psafepoint (or whose slot address is taken) must receive a slot home.
  (define barrier-sets '())
  (define safepoint-tbl (make-hash))
  (for ([it (in-vector items)] [i (in-naturals)])
    (cond
      [(pitem-barrier? it)
       (define out-bits (vector-ref live-out i))
       (define live-pvs
         (for/list ([idx (in-list (bs-members out-bits))])
           (vector-ref pvregs idx)))
       (set! barrier-sets (cons live-pvs barrier-sets))
       (when (psafepoint? it)
         (define sid (psafepoint-site-id it))
         (when (hash-has-key? safepoint-tbl sid)
           (error 'rv64-backend "duplicate psafepoint site id ~s" sid))
         (hash-set! safepoint-tbl sid
                    (pcode-safepoint-site sid (psafepoint-kind it)
                                          live-pvs i)))]
      [else (void)]))
  (define barrier-pvregs
    (for/fold ([acc '()]) ([pvs (in-list barrier-sets)])
      (for/fold ([acc* acc]) ([pv (in-list pvs)])
        (set-add-pv acc* pv))))
  (pcode-liveness items blocks-idx item-idx pvregs pv-index successors
                  live-in live-out label-node home-pvregs control-pvregs
                  barrier-pvregs addr-pvregs safepoint-tbl))

;; Small pvreg set helpers that preserve this module's pvreg struct semantics.
(define (set-add-pv s pv)
  (cond
    [(member pv s) s]
    [else (cons pv s)]))
(define (set-member-pv? s pv) (and (member pv s) #t))

;; ---------------------------------------------------------------------------
;; liveness -> interference graph

(define (build-pcode-interference lv)
  (define items (pcode-liveness-items lv))
  (define n (vector-length items))
  (define pv-index (pcode-liveness-pvreg-index lv))
  (define pvregs (pcode-liveness-pvregs lv))
  (define npv (vector-length pvregs))
  (define graph (make-vector npv 0))
  (define (add-edge! a b)
    (unless (= a b)
      (vector-set! graph a (bitwise-ior (vector-ref graph a)
                                        (arithmetic-shift 1 b)))
      (vector-set! graph b (bitwise-ior (vector-ref graph b)
                                        (arithmetic-shift 1 a)))))
  (define (add-conflicts! d neighbors-bits)
    (define dbit (arithmetic-shift 1 d))
    (define rest (bitwise-and neighbors-bits (bitwise-not dbit)))
    (for ([nbr (in-list (bs-members rest))])
      (add-edge! d nbr)))
  (for ([it (in-vector items)] [i (in-naturals)])
    (define live-out (vector-ref (pcode-liveness-live-out-vectors lv) i))
    (define-values (u d) (item-home-uses-defs it))
    (define def-ids (map (lambda (pv) (hash-ref pv-index pv)) d))
    (define defs-bits (for/fold ([b 0]) ([d* (in-list def-ids)]) (bs-add b d*)))
    (define live-or-defs (bitwise-ior live-out defs-bits))
    (for ([d* (in-list def-ids)])
      (add-conflicts! d* live-or-defs))
    ;; Control-local scratch/base pvregs are defined+used inside this item and
    ;; must be in registers.  Conflict with every value live across the item.
    (define locals (item-local-pvregs it))
    (define local-ids (map (lambda (pv) (hash-ref pv-index pv)) locals))
    (when (pair? local-ids)
      (define local-bits (for/fold ([b 0]) ([v (in-list local-ids)]) (bs-add b v)))
      (for ([v (in-list local-ids)])
        (add-conflicts! v (bitwise-ior live-out local-bits)))))
  graph)

;; ---------------------------------------------------------------------------
;; allocation

(struct pcode-allocation
  (liveness
   available-registers   ; vector/list of canonical physical reg symbols
   colors                ; hash pvreg -> physical register symbol
   slots                 ; hash pvreg -> deterministic ordinal among slot homes
   register-pvregs       ; list of pvregs with register homes
   slot-pvregs           ; list of pvregs with slot homes
   unspillable-pvregs    ; list of pvregs forced to registers
   must-slot-pvregs      ; list of barrier/addr pvregs forced to slots
   slot-count)           ; number of distinct home-pool slot ordinals used
  #:transparent)

(define (pv-set->list s pvregs)
  (for/list ([pv (in-vector pvregs)]
             #:when (and (member pv s) #t))
    pv))

(define (check-allocation-invariants! lv graph pvregs pv-index colors slots
                                      avail must-slot unspillable)
  (define npv (vector-length pvregs))
  (define (pv-id i) (pvreg-id (vector-ref pvregs i)))
  (define (fail fmt . args)
    (apply error 'rv64-backend fmt args))
  (for ([i (in-range npv)])
    (define c (vector-ref colors i))
    (define s (vector-ref slots i))
    (when (and c s)
      (fail "pvreg ~s received both register ~a and slot ~a" (pv-id i) c s))
    (unless (or c (exact-nonnegative-integer? s))
      (fail "pvreg ~s has no home" (pv-id i)))
    (when c
      (unless (member c avail)
        (fail "pvreg ~s received unavailable register ~a" (pv-id i) c))))
  (for ([pv (in-list must-slot)])
    (define i (hash-ref pv-index pv))
    (when (vector-ref colors i)
      (fail "must-slot pvreg ~s received register home ~a"
            (pv-id i) (vector-ref colors i)))
    (unless (exact-nonnegative-integer? (vector-ref slots i))
      (fail "must-slot pvreg ~s has no slot home" (pv-id i))))
  (for ([pv (in-list unspillable)])
    (define i (hash-ref pv-index pv))
    (unless (vector-ref colors i)
      (fail "must-register pvreg ~s has no register home" (pv-id i)))
    (when (vector-ref slots i)
      (fail "must-register pvreg ~s received slot home ~a"
            (pv-id i) (vector-ref slots i))))
  ;; Interference edges must keep both register and slot homes distinct.
  (for ([i (in-range npv)])
    (for ([j (in-list (bs-members (vector-ref graph i)))]
          #:when (< i j))
      (define ci (vector-ref colors i))
      (define cj (vector-ref colors j))
      (when (and ci cj (equal? ci cj))
        (fail "interfering pvregs ~s and ~s share register ~a"
              (pv-id i) (pv-id j) ci))
      (define si (vector-ref slots i))
      (define sj (vector-ref slots j))
      (when (and (exact-nonnegative-integer? si)
                 (exact-nonnegative-integer? sj)
                 (= si sj))
        (fail "interfering pvregs ~s and ~s share slot ordinal ~a"
              (pv-id i) (pv-id j) si))))
  ;; Every safepoint live pvreg must have a slot home.
  (for ([(sid site) (in-hash (pcode-liveness-safepoint-sites lv))])
    (for ([pv (in-list (pcode-safepoint-site-pvregs site))])
      (define i (hash-ref pv-index pv))
      (when (vector-ref colors i)
        (fail "safepoint ~a live pvreg ~s received register home ~a"
              sid (pv-id i) (vector-ref colors i)))
      (unless (exact-nonnegative-integer? (vector-ref slots i))
        (fail "safepoint ~a live pvreg ~s has no slot home"
              sid (pv-id i)))))
  (void))

(define (allocate-pcode-homes code
                              #:available-registers [available (pcode-available-registers)]
                              #:unspillable [extra-unspillable '()]
                              #:spill-weight [spill-weight-fn #f])
  (define lv (analyze-pcode-liveness code))
  (define pvregs (pcode-liveness-pvregs lv))
  (define pv-index (pcode-liveness-pvreg-index lv))
  (define npv (vector-length pvregs))
  (define avail (remove-duplicates available))
  (when (null? avail)
    (error 'rv64-backend "no registers available for pcode allocation"))
  (define k (length avail))
  (define graph (build-pcode-interference lv))

  (define extra-unspillable-list
    (filter (lambda (pv)
              (and (pvreg? pv) (hash-has-key? pv-index pv)))
            (if (set? extra-unspillable)
                (set->list extra-unspillable)
                extra-unspillable)))
  (define control-unspillable (pv-set->list (pcode-liveness-control-pvregs lv) pvregs))
  (define unspillable
    (remove-duplicates (append control-unspillable extra-unspillable-list)))
  (define barrier-must-slot
    (pv-set->list (pcode-liveness-barrier-pvregs lv) pvregs))
  (define addr-must-slot
    (pv-set->list (pcode-liveness-addr-pvregs lv) pvregs))
  (define must-slot-known
    (remove-duplicates
     (filter (lambda (pv) (hash-has-key? pv-index pv))
             (append barrier-must-slot addr-must-slot))))
  (for ([pv (in-list unspillable)])
    (when (member pv must-slot-known)
      (error 'rv64-backend
             "unspillable virtual register ~s cannot have a slot home" pv)))

  (define unspillable-ids
    (list->vector
     (sort (map (lambda (pv) (hash-ref pv-index pv)) unspillable) <)))
  (define must-slot-bits
    (for/fold ([b 0]) ([pv (in-list must-slot-known)])
      (bs-add b (hash-ref pv-index pv))))
  (define unspillable-bits
    (for/fold ([b 0]) ([i (in-vector unspillable-ids)]) (bs-add b i)))

  ;; 1. Color all unspillables first.  Any spillable neighbor simply cannot use
  ;;    those colors, and is spilled later if pressure demands it.
  (define colors (make-vector npv #f))
  (define (color-unspillables)
    ;; Deterministic DSATUR-style backtracking on the unspillable subgraph.
    (define assignments (make-vector npv #f))
    (define (uncolored-list)
      (for/list ([i (in-vector unspillable-ids)] #:unless (vector-ref assignments i))
        i))
    (define (neighbor-saturation i)
      (define used (make-hash))
      (for ([j (in-list (bs-members (bitwise-and (vector-ref graph i)
                                                 unspillable-bits)))])
        (define c (vector-ref assignments j))
        (when c (hash-set! used c #t)))
      (hash-count used))
    (define (node-unspillable-degree i)
      (bs-count (bitwise-and (vector-ref graph i) unspillable-bits)))
    (define (rec)
      (define pending (uncolored-list))
      (cond
        [(null? pending) #t]
        [else
         (define v
           (car
            (sort pending
                  (lambda (a b)
                    (define sa (neighbor-saturation a))
                    (define sb (neighbor-saturation b))
                    (define da (node-unspillable-degree a))
                    (define db (node-unspillable-degree b))
                    (cond
                      [(not (= sa sb)) (> sa sb)]
                      [(not (= da db)) (> da db)]
                      [else (< a b)])))))
         (define occupied
           (for/set ([j (in-list (bs-members (bitwise-and (vector-ref graph v)
                                                          unspillable-bits)))]
                     #:when (vector-ref assignments j))
             (vector-ref assignments j)))
         (let loop ([rs avail])
           (cond
             [(null? rs) #f]
             [else
              (define r (car rs))
              (cond
                [(set-member? occupied r) (loop (cdr rs))]
                [else
                 (vector-set! assignments v r)
                 (cond
                   [(rec) #t]
                   [else
                    (vector-set! assignments v #f)
                    (loop (cdr rs))])])]))]))
    (unless (rec)
      (define names
        (for/list ([i (in-vector unspillable-ids)]) (pvreg-id (vector-ref pvregs i))))
      (error 'rv64-backend
             "cannot assign registers to unspillable virtual registers ~s with ~a available registers"
             names k))
    (for ([i (in-vector unspillable-ids)])
      (vector-set! colors i (vector-ref assignments i))))
  (color-unspillables)

  ;; 2. Spill costs for ordinary pvregs.
  (define occurrences (make-vector npv 0))
  (for ([it (in-vector (pcode-liveness-items lv))])
    (define-values (u d) (item-home-uses-defs it))
    (for ([pv (in-list u)])
      (define i (hash-ref pv-index pv))
      (vector-set! occurrences i (add1 (vector-ref occurrences i))))
    (for ([pv (in-list d)])
      (define i (hash-ref pv-index pv))
      (vector-set! occurrences i (add1 (vector-ref occurrences i)))))
  (define spill-weight
    (or spill-weight-fn
        (lambda (pv)
          (define i (hash-ref pv-index pv))
          (max 1 (vector-ref occurrences i)))))

  ;; 3. Chaitin-style simplify/select over spillable pvregs.  Must-slot
  ;;    pvregs are excluded from register coloring; unspillable neighbors count
  ;;    toward degree so a node is simplified only when a color is guaranteed.
  (define remaining
    (for/fold ([b 0]) ([i (in-range npv)])
      (if (or (bs-member? unspillable-bits i)
              (bs-member? must-slot-bits i))
          b
          (bs-add b i))))
  (define (spillable-neighbors i)
    (bitwise-and (vector-ref graph i)
                 (bitwise-not must-slot-bits)))
  (define (degree-in i remaining-mask)
    (define nbrs (spillable-neighbors i))
    (bs-count (bitwise-ior (bitwise-and nbrs unspillable-bits)
                           (bitwise-and nbrs remaining-mask))))
  (define stack '())
  (let loop ()
    (unless (zero? remaining)
      (define ids (for/list ([i (in-list (bs-members remaining))]
                             #:unless (bs-member? unspillable-bits i))
                    i))
      (define low
        (for/first ([i (in-list ids)]
                    #:when (< (degree-in i remaining) k))
          i))
      (define chosen
        (or low
            (car
             (sort ids
                   (lambda (a b)
                     (define da (max 1 (degree-in a remaining)))
                     (define db (max 1 (degree-in b remaining)))
                     (define wa (/ (spill-weight (vector-ref pvregs a)) da))
                     (define wb (/ (spill-weight (vector-ref pvregs b)) db))
                     (if (= wa wb) (< a b) (< wa wb)))))))
      (set! stack (cons chosen stack))
      (set! remaining (bitwise-and remaining (bitwise-not (arithmetic-shift 1 chosen))))
      (loop)))

  ;; Select colors: stack head was removed last, color it first.
  (for ([i (in-list stack)])
    (define occupied
      (for/set ([j (in-list (bs-members (vector-ref graph i)))]
                #:when (vector-ref colors j))
        (vector-ref colors j)))
    (define chosen
      (for/first ([r (in-list avail)]
                  #:unless (set-member? occupied r))
        r))
    (when chosen (vector-set! colors i chosen)))

  ;; 4. Color spillable slot homes over the same interference graph so
  ;;    disjoint values can reuse one fixed frame slot.  A slot color is only
  ;;    assigned to pvregs that did not get a register home.
  (define slot-ids
    (for/list ([i (in-range npv)] #:unless (vector-ref colors i)) i))
  (define slot-order
    (sort slot-ids
          (lambda (a b)
            (define da (bs-count (vector-ref graph a)))
            (define db (bs-count (vector-ref graph b)))
            (if (= da db) (< a b) (> da db)))))
  (define slot-colors (make-vector npv #f))
  (for ([i (in-list slot-order)])
    (define occupied
      (for/set ([j (in-list (bs-members (vector-ref graph i)))]
                #:when (vector-ref slot-colors j))
        (vector-ref slot-colors j)))
    (define c
      (for/first ([c (in-naturals)] #:unless (set-member? occupied c)) c))
    (vector-set! slot-colors i c))

  ;; 5. Build result maps with dense slot ordinals after spill-slot reuse.
  (define color-map (make-hash))
  (define slot-map (make-hash))
  (define register-pvs '())
  (define slot-pvs '())
  (for ([pv (in-vector pvregs)] [i (in-naturals)])
    (define c (vector-ref colors i))
    (if c
        (begin
          (hash-set! color-map pv (rv64-canonical-preg c))
          (set! register-pvs (cons pv register-pvs)))
        (begin
          (hash-set! slot-map pv (vector-ref slot-colors i))
          (set! slot-pvs (cons pv slot-pvs)))))
  (define final-slot-count
    (for/fold ([m 0]) ([(pv ordinal) (in-hash slot-map)])
      (max m (add1 ordinal))))
  (check-allocation-invariants! lv graph pvregs pv-index colors slot-colors
                                avail must-slot-known unspillable)
  (pcode-allocation lv avail color-map slot-map
                    (reverse register-pvs) (reverse slot-pvs) unspillable
                    (sort must-slot-known
                          (lambda (a b)
                            (< (hash-ref pv-index a) (hash-ref pv-index b))))
                    final-slot-count))

(define (pcode-allocation-home-map alloc slot-offset)
  (define colors (pcode-allocation-colors alloc))
  (define slots (pcode-allocation-slots alloc))
  (define h (make-hash))
  (for ([(pv r) (in-hash colors)])
    (hash-set! h pv (home-reg r)))
  (for ([(pv ordinal) (in-hash slots)])
    (hash-set! h pv (home-slot (slot-offset pv ordinal))))
  h)
