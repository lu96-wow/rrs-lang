#lang racket/base

;; Assignment: vreg -> physical register or spill-slot home.
;;
;; The pass is split into orthogonal pieces:
;;   1. optional call-live demotion (Chez-style ref/save weight trade-off);
;;   2. spill slot coloring over the exact interference graph restricted to
;;      spilled vregs, with move-affinity reuse;
;;   3. reusable caller-save slots at call sites;
;;   4. operand rewrite to located LIR (no vregs remain).
;;
;; All compiler-generated spill/call-save slots are uniform 8-byte raw words:
;; scalar vregs use the canonical 64-bit register representation throughout
;; the backend, so no per-width spill slot class is needed.

(provide (struct-out located-function)
         (struct-out located-program)
         assign-function
         assign-program)

(require racket/list
         racket/set
         racket/vector
         "../../common/api.rkt"
         "../../lang/rt/diagnostic.rkt"
         "ir.rkt"
         "liveness.rkt"
         "regalloc.rkt")

(define current-assign-loc (make-parameter #f))

(define (assign-error fmt . args)
  (rt-error 'rt-assign (apply format fmt args)
            (or (current-assign-loc)
                (origin 'rt-assign 'unknown #f))))

(struct located-function
  (function            ; lir-function with assigned operands and extended slots
   home                ; vector vreg-id -> lir-preg or lir-slot-op
   nparams
   slot-count          ; total slots in the located function
   spill-slot-map      ; hash vreg-id -> global slot id
   call-live-map       ; hash (cons block-idx item-idx) -> sorted global slot ids
   call-save-map       ; hash (cons block-idx item-idx) -> list (preg-symbol . slot-id)
   liveness
   allocation)
  #:transparent)

(struct located-program (entry functions globals) #:transparent)

;; ---------------------------------------------------------------------------
;; spill slot coloring

(define (color-spill-slots graph spilled-mask nvregs move-hints ref-weight)
  (define spilled-ids (bitset-members spilled-mask))
  (define (move-weight v)
    (for/sum ([h (in-list (vector-ref move-hints v))]
              #:when (bitset-member? spilled-mask (car h)))
      (cdr h)))
  (define (conflict-degree v)
    (bitset-count (bitset-intersect (vector-ref graph v) spilled-mask)))
  (define ordered
    (sort spilled-ids
          (lambda (a b)
            (define wa (move-weight a))
            (define wb (move-weight b))
            (cond
              [(> wa wb) #t]
              [(< wa wb) #f]
              [else
               (define da (conflict-degree a))
               (define db (conflict-degree b))
               (cond
                 [(> da db) #t]
                 [(< da db) #f]
                 [else
                  (define ra (vector-ref ref-weight a))
                  (define rb (vector-ref ref-weight b))
                  (cond
                    [(> ra rb) #t]
                    [(< ra rb) #f]
                    [else (< a b)])])]))))
  (define members (make-vector (max 1 nvregs) 0))
  (define slot-of (make-vector nvregs #f))
  (define slot-count 0)
  (define (slot-free? s conflict)
    (zero? (bitwise-and conflict (vector-ref members s))))
  (for ([v (in-list ordered)])
    (define conflict
      (bitwise-and (vector-ref graph v) spilled-mask))
    (define hinted
      (for/first ([h (in-list (vector-ref move-hints v))]
                  #:when (let ([u (car h)])
                           (and (bitset-member? spilled-mask u)
                                (vector-ref slot-of u)
                                (slot-free? (vector-ref slot-of u) conflict))))
        (vector-ref slot-of (car h))))
    (define chosen
      (or hinted
          (for/first ([s (in-range slot-count)]
                      #:when (slot-free? s conflict))
            s)
          (let ([s slot-count])
            (set! slot-count (add1 s))
            s)))
    (vector-set! slot-of v chosen)
    (vector-set! members chosen
                 (bitwise-ior (vector-ref members chosen)
                              (arithmetic-shift 1 v))))
  (values slot-of slot-count))

;; ---------------------------------------------------------------------------
;; operand / instruction rewriting

(define (rewrite-operand o home nvregs)
  (cond
    [(lir-vreg? o)
     (define id (lir-vreg-id o))
     (unless (and (exact-nonnegative-integer? id) (< id nvregs))
       (assign-error "vreg ~a out of range 0..~a" id (sub1 nvregs)))
     (or (vector-ref home id)
         (assign-error "vreg ~a has no home" id))]
    [(or (lir-imm? o) (lir-preg? o) (lir-slot-op? o)
         (lir-global-op? o) (lir-label-op? o) (lir-code-ref? o))
     o]
    [else (assign-error "invalid operand: ~s" o)]))

(define (rewrite-operand/opt o home nvregs)
  (and o (rewrite-operand o home nvregs)))

(define (rewrite-call-arg arg home nvregs)
  (cond
    [(lir-call-arg-raw? arg)
     (lir-call-arg-raw (rewrite-operand (lir-call-arg-raw-operand arg)
                                        home nvregs)
                       (lir-call-arg-raw-type arg)
                       (lir-call-arg-raw-width arg)
                       (lir-call-arg-raw-align arg)
                       (lir-call-arg-raw-index arg))]
    [(lir-call-arg-aggregate? arg)
     (lir-call-arg-aggregate
      (rewrite-operand (lir-call-arg-aggregate-addr-operand arg)
                       home nvregs)
      (lir-call-arg-aggregate-type arg)
      (lir-call-arg-aggregate-size arg)
      (lir-call-arg-aggregate-align arg)
      (lir-call-arg-aggregate-index arg))]
    [else (assign-error "invalid call arg: ~s" arg)]))

(define (rewrite-call-args args home nvregs)
  (for/vector ([a (in-vector args)])
    (rewrite-call-arg a home nvregs)))

(define (rewrite-asm-binding b home nvregs)
  (cond
    [(lir-asm-in? b)
     (lir-asm-in (rewrite-operand (lir-asm-in-vreg b) home nvregs)
                 (lir-asm-in-asm-name b)
                 (lir-asm-in-type b))]
    [(lir-asm-out? b)
     (lir-asm-out (rewrite-operand (lir-asm-out-vreg b) home nvregs)
                  (lir-asm-out-asm-name b)
                  (lir-asm-out-type b))]
    [(lir-asm-inout? b)
     (lir-asm-inout (rewrite-operand (lir-asm-inout-vreg b) home nvregs)
                    (lir-asm-inout-asm-name b)
                    (lir-asm-inout-type b))]
    [(lir-asm-temp? b)
     (lir-asm-temp (rewrite-operand (lir-asm-temp-vreg b) home nvregs)
                   (lir-asm-temp-asm-name b)
                   (lir-asm-temp-type b))]
    [else (assign-error "invalid asm binding: ~s" b)]))

(define (rewrite-asm-desc desc home nvregs)
  (lir-asm-descriptor
   (for/vector ([b (in-vector (lir-asm-descriptor-bindings desc))])
     (rewrite-asm-binding b home nvregs))
   (for/vector ([fr (in-vector (lir-asm-descriptor-fixed desc))])
     (lir-asm-fixed (rewrite-operand (lir-asm-fixed-vreg fr) home nvregs)
                    (lir-asm-fixed-preg fr)))
   (lir-asm-descriptor-effects desc)
   (lir-asm-descriptor-instrs desc)))

(define (rewrite-instr inst home nvregs)
  (cond
    [(lir-param? inst)
     (lir-param (rewrite-operand (lir-param-dst inst) home nvregs)
                (lir-param-index inst)
                (lir-param-loc inst))]
    [(lir-const? inst)
     (lir-const (rewrite-operand (lir-const-dst inst) home nvregs)
                (lir-const-value inst)
                (lir-const-loc inst))]
    [(lir-mov? inst)
     (lir-mov (rewrite-operand (lir-mov-dst inst) home nvregs)
              (rewrite-operand (lir-mov-src inst) home nvregs)
              (lir-mov-loc inst))]
    [(lir-unop? inst)
     (lir-unop (lir-unop-op inst)
               (lir-unop-type inst)
               (rewrite-operand (lir-unop-dst inst) home nvregs)
               (rewrite-operand (lir-unop-src inst) home nvregs)
               (lir-unop-loc inst))]
    [(lir-binop? inst)
     (lir-binop (lir-binop-op inst)
                (lir-binop-type inst)
                (rewrite-operand (lir-binop-dst inst) home nvregs)
                (rewrite-operand (lir-binop-a inst) home nvregs)
                (rewrite-operand (lir-binop-b inst) home nvregs)
                (lir-binop-loc inst))]
    [(lir-cast? inst)
     (lir-cast (lir-cast-op inst)
               (lir-cast-src-type inst)
               (lir-cast-dst-type inst)
               (rewrite-operand (lir-cast-dst inst) home nvregs)
               (rewrite-operand (lir-cast-src inst) home nvregs)
               (lir-cast-loc inst))]
    [(lir-load? inst)
     (lir-load (lir-load-type inst)
               (rewrite-operand (lir-load-dst inst) home nvregs)
               (rewrite-operand (lir-load-addr inst) home nvregs)
               (lir-load-offset inst)
               (lir-load-loc inst))]
    [(lir-store? inst)
     (lir-store (lir-store-type inst)
                (rewrite-operand (lir-store-value inst) home nvregs)
                (rewrite-operand (lir-store-addr inst) home nvregs)
                (lir-store-offset inst)
                (lir-store-loc inst))]
    [(lir-global-load? inst)
     (lir-global-load (rewrite-operand (lir-global-load-dst inst) home nvregs)
                      (lir-global-load-global inst)
                      (lir-global-load-type inst)
                      (lir-global-load-loc inst))]
    [(lir-global-store? inst)
     (lir-global-store (lir-global-store-global inst)
                       (rewrite-operand (lir-global-store-value inst) home nvregs)
                       (lir-global-store-type inst)
                       (lir-global-store-loc inst))]
    [(lir-addr-of? inst)
     (define target (lir-addr-of-target inst))
     (lir-addr-of (rewrite-operand (lir-addr-of-dst inst) home nvregs)
                  (if (lir-vreg? target)
                      (rewrite-operand target home nvregs)
                      target)
                  (lir-addr-of-loc inst))]
    [(lir-copy-bytes? inst)
     (lir-copy-bytes (rewrite-operand (lir-copy-bytes-dst-addr inst)
                                      home nvregs)
                     (rewrite-operand (lir-copy-bytes-src-addr inst)
                                      home nvregs)
                     (lir-copy-bytes-size inst)
                     (lir-copy-bytes-loc inst))]
    [(lir-zero-bytes? inst)
     (lir-zero-bytes (rewrite-operand (lir-zero-bytes-dst-addr inst)
                                      home nvregs)
                     (lir-zero-bytes-size inst)
                     (lir-zero-bytes-loc inst))]
    [(lir-call? inst)
     (lir-call (rewrite-operand/opt (lir-call-dst inst) home nvregs)
               (lir-call-callee inst)
               (rewrite-call-args (lir-call-args inst) home nvregs)
               (rewrite-operand/opt (lir-call-sret inst) home nvregs)
               (lir-call-loc inst))]
    [(lir-call-ptr? inst)
     (lir-call-ptr (rewrite-operand/opt (lir-call-ptr-dst inst) home nvregs)
                   (rewrite-operand (lir-call-ptr-target inst) home nvregs)
                   (lir-call-ptr-sig inst)
                   (rewrite-call-args (lir-call-ptr-args inst) home nvregs)
                   (rewrite-operand/opt (lir-call-ptr-sret inst) home nvregs)
                   (lir-call-ptr-loc inst))]
    [(lir-asm? inst)
     (lir-asm (rewrite-asm-desc (lir-asm-desc inst) home nvregs)
              (lir-asm-loc inst))]
    [else (assign-error "invalid instruction: ~s" inst)]))

(define (rewrite-term term home nvregs)
  (cond
    [(term-jump? term) term]
    [(term-branch? term)
     (term-branch (term-branch-op term)
                  (rewrite-operand (term-branch-a term) home nvregs)
                  (rewrite-operand (term-branch-b term) home nvregs)
                  (term-branch-true-label term)
                  (term-branch-false-label term)
                  (term-branch-loc term))]
    [(term-ret? term)
     (term-ret (rewrite-operand/opt (term-ret-value term) home nvregs)
               (term-ret-loc term))]
    [(term-unreachable? term) term]
    [(term-tailcall? term)
     (term-tailcall (term-tailcall-callee term)
                    (rewrite-call-args (term-tailcall-args term) home nvregs)
                    (rewrite-operand/opt (term-tailcall-sret term) home nvregs)
                    (term-tailcall-loc term))]
    [(term-tailcall-ptr? term)
     (term-tailcall-ptr (rewrite-operand (term-tailcall-ptr-target term)
                                         home nvregs)
                        (term-tailcall-ptr-sig term)
                        (rewrite-call-args (term-tailcall-ptr-args term)
                                           home nvregs)
                        (rewrite-operand/opt (term-tailcall-ptr-sret term)
                                             home nvregs)
                        (term-tailcall-ptr-loc term))]
    [else (assign-error "invalid terminator: ~s" term)]))

;; ---------------------------------------------------------------------------
;; function assignment

(define (assign-function fn liveness alloc)
  (unless (and (lir-function? fn)
               (liveness-result? liveness)
               (allocation? alloc))
    (assign-error "assign-function expects lir-function, liveness, allocation"))
  (parameterize ([current-assign-loc
                  (or (lir-function-loc fn)
                      (origin 'rt-assign 'function #f))])
    (assign-function/impl fn liveness alloc)))

(define (assign-function/impl fn liveness alloc)
  (define name (lir-function-name fn))
  (define nvregs (lir-function-nvregs fn))
  (define nparams (lir-function-nparams fn))
  (define colors (vector-copy (allocation-colors alloc)))
  (define spilled (allocation-spilled alloc))
  (define fixed-map (allocation-fixed-map alloc))
  (define graph (allocation-interference alloc))
  (define move-hints (allocation-move-hints alloc))
  (define ref-weight (allocation-ref-weight alloc))
  (define save-weight (allocation-call-save-weight alloc))
  (define spill-weight (allocation-spill-weight alloc))
  (define original-slots (lir-function-slots fn))
  (define base-slot (vector-length original-slots))

  ;; 1. Chez-style call-live demotion: if reloading at uses is cheaper than
  ;;    save/restore around call sites, give the vreg a slot home.
  (for ([v (in-range nvregs)])
    (define c (vector-ref colors v))
    (when (and c
               (not (hash-has-key? fixed-map v))
               (> (vector-ref ref-weight v) 0)
               (> (vector-ref save-weight v) (vector-ref ref-weight v)))
      (vector-set! colors v #f)
      (set! spilled (bitwise-ior spilled (arithmetic-shift 1 v)))))

  ;; 2. Color spill slots among spilled vregs.
  (define-values (v->spill-color spill-slot-count)
    (color-spill-slots graph spilled nvregs move-hints ref-weight))

  ;; 3. Global slot table extension: spill slots then reusable call-save area.
  (define save-base (+ base-slot spill-slot-count))
  (define call-live-map (make-hash))
  (define call-save-map (make-hash))
  (define max-save-count 0)
  (define blocks (lir-function-blocks fn))
  (for ([b (in-vector blocks)] [bi (in-naturals)])
    (define instrs (lir-block-instrs b))
    (for ([inst (in-vector instrs)] [ii (in-naturals)])
      (when (or (lir-call? inst) (lir-call-ptr? inst))
        (define live-bits (liveness-call-live-bitset liveness bi ii))
        (define live-ids (bitset-members live-bits))
        (define slot-live
          (for/list ([v (in-list live-ids)]
                     #:when (not (vector-ref colors v)))
            (define col (vector-ref v->spill-color v))
            (unless col
              (assign-error "spilled vreg ~a has no spill slot in ~a" v name))
            (+ base-slot col)))
        (define reg-live
          (for/list ([v (in-list live-ids)]
                     #:when (vector-ref colors v))
            v))
        (define reg-saves
          (for/list ([v (in-list reg-live)] [rank (in-naturals)])
            (cons (vector-ref colors v) (+ save-base rank))))
        (set! max-save-count (max max-save-count (length reg-saves)))
        (hash-set! call-save-map (cons bi ii) reg-saves)
        (hash-set! call-live-map (cons bi ii)
                   (sort (remove-duplicates
                          (append slot-live (map cdr reg-saves)))
                         <)))))

  (define fn-loc (lir-function-loc fn))
  (define spill-slots
    (for/list ([i (in-range spill-slot-count)])
      (lir-slot (+ base-slot i) 'spill 'b64 8 8
                (format "spill~a" i) fn-loc)))
  (define call-save-slots
    (for/list ([i (in-range max-save-count)])
      (lir-slot (+ save-base i) 'spill 'b64 8 8
                (format "callsave~a" i) fn-loc)))
  (define new-slots
    (list->vector
     (append (vector->list original-slots)
             spill-slots
             call-save-slots)))
  (define total-slot-count (vector-length new-slots))

  ;; 4. Build home vector and spill slot metadata.
  (define home (make-vector nvregs #f))
  (define spill-slot-map (make-hash))
  (for ([v (in-range nvregs)])
    (define c (vector-ref colors v))
    (cond
      [c
       (vector-set! home v (lir-preg c))]
      [else
       (define col (vector-ref v->spill-color v))
       (unless col
         (assign-error "vreg ~a has neither register nor spill slot in ~a"
                v name))
       (define sid (+ base-slot col))
       (vector-set! home v (lir-slot-op sid))
       (hash-set! spill-slot-map v sid)]))

  ;; 5. Rewrite all operands.
  (define new-blocks
    (for/vector ([b (in-vector blocks)])
      (lir-block (lir-block-label b)
                 (for/vector ([inst (in-vector (lir-block-instrs b))])
                   (rewrite-instr inst home nvregs))
                 (rewrite-term (lir-block-term b) home nvregs))))
  (define new-fn
    (lir-function name nparams (lir-function-ret-type fn) nvregs
                  new-slots
                  (lir-function-sret-param? fn)
                  new-blocks
                  (lir-function-loc fn)))
  ;; Keep the recorded allocation consistent with the post-demotion homes.
  (define final-allocation
    (allocation (allocation-function alloc)
                (allocation-liveness alloc)
                (allocation-nvregs alloc)
                (allocation-available-registers alloc)
                spilled
                colors
                (allocation-fixed-map alloc)
                (allocation-precolored alloc)
                (allocation-interference alloc)
                (allocation-move-hints alloc)
                (allocation-ref-weight alloc)
                (allocation-call-save-weight alloc)
                (allocation-spill-weight alloc)))

  (located-function new-fn home nparams total-slot-count
                    spill-slot-map
                    call-live-map call-save-map
                    liveness
                    final-allocation))

(define (assign-program program liveness-by-name alloc-by-name)
  (define located-fns
    (for/vector ([fn (in-vector (lir-program-functions program))])
      (parameterize ([current-assign-loc
                      (or (lir-function-loc fn)
                          (origin 'rt-assign 'function #f))])
        (define name (lir-function-name fn))
        (define lv (hash-ref liveness-by-name name
                             (lambda ()
                               (assign-error "missing liveness for ~a" name))))
        (define al (hash-ref alloc-by-name name
                             (lambda ()
                               (assign-error "missing allocation for ~a" name))))
        (assign-function fn lv al))))
  (located-program (lir-program-entry program)
                   located-fns
                   (lir-program-globals program)))
