#lang racket/base

;; Small deterministic LIR optimizer.
;;
;; Rules (kept intentionally local and low-risk):
;;   1. pure constant folding / algebraic simplification for unop/binop;
;;   2. same-block constant/mov propagation, stopped at every non-pure
;;      instruction (call/asm/load/store/global access are barriers);
;;   3. constant branch -> unconditional jump;
;;   4. unreachable-block pruning;
;;   5. dead pure definition elimination using liveness + analyzer effects.

(provide optimize-program
         optimize-function)

(require racket/list
         racket/vector
         "ir.rkt"
         "analyzer.rkt"
         "liveness.rkt")

(define mask64 #xFFFFFFFFFFFFFFFF)
(define (to-u64 n) (bitwise-and n mask64))
(define (signed64 bits)
  (if (>= bits #x8000000000000000)
      (- bits #x10000000000000000)
      bits))

(define (int-type-width t)
  (case t
    [(b8 s8) 8]
    [(b16 s16) 16]
    [(b32 s32 char) 32]
    [(b64 s64) 64]
    [(bool) 1]
    [else #f]))

(define (int-type-signed? t)
  (and (memq t '(s8 s16 s32 s64)) #t))

(define (wrap-to-type type bits64)
  (define w (int-type-width type))
  (unless w
    (error 'optimize "not an integer/bool type for folding: ~s" type))
  (if (eq? type 'bool)
      (if (zero? (bitwise-and bits64 1)) 0 1)
      (let* ([mask (sub1 (arithmetic-shift 1 w))]
             [low (bitwise-and bits64 mask)])
        (cond
          [(int-type-signed? type)
           (define sign-bit (arithmetic-shift 1 (sub1 w)))
           (if (>= low sign-bit) (- low (arithmetic-shift 1 w)) low)]
          [else low]))))

(define (value->machine-bits type value)
  (define wrapped (wrap-to-type type value))
  (to-u64 wrapped))

(define (fold-unop op type v)
  (case op
    [(neg)
     (define b (value->machine-bits type v))
     (wrap-to-type type (to-u64 (- b)))]
    [(bnot)
     (define b (value->machine-bits type v))
     (wrap-to-type type (to-u64 (bitwise-not b)))]
    [(lnot)
     (if (zero? v) 1 0)]
    [else #f]))

(define (fold-binop op type a b)
  (define w (int-type-width type))
  (cond
    [(memq op '(land lor))
     (case op
       [(land) (if (and (not (zero? a)) (not (zero? b))) 1 0)]
       [(lor) (if (or (not (zero? a)) (not (zero? b))) 1 0)])]
    [(not w) #f]
    [else
     (define ab (value->machine-bits type a))
     (define bb (value->machine-bits type b))
     (define unsigned? (not (int-type-signed? type)))
     (case op
       [(+)
        (wrap-to-type type (to-u64 (+ ab bb)))]
       [(-)
        (wrap-to-type type (to-u64 (- ab bb)))]
       [(*)
        (wrap-to-type type (to-u64 (* ab bb)))]
       [(/)
        (if (zero? bb)
            #f
            (let ([q (if unsigned?
                         (quotient ab bb)
                         (quotient (signed64 ab) (signed64 bb)))])
              (wrap-to-type type (to-u64 q))))]
       [(rem)
        (if (zero? bb)
            #f
            (let ([r (if unsigned?
                         (remainder ab bb)
                         (remainder (signed64 ab) (signed64 bb)))])
              (wrap-to-type type (to-u64 r))))]
       [(band) (wrap-to-type type (to-u64 (bitwise-and ab bb)))]
       [(bor) (wrap-to-type type (to-u64 (bitwise-ior ab bb)))]
       [(bxor) (wrap-to-type type (to-u64 (bitwise-xor ab bb)))]
       [(=) (if (= ab bb) 1 0)]
       [(!=) (if (= ab bb) 0 1)]
       [(<)
        (if (if unsigned? (< ab bb) (< (signed64 ab) (signed64 bb))) 1 0)]
       [(<=)
        (if (if unsigned? (<= ab bb) (<= (signed64 ab) (signed64 bb))) 1 0)]
       [(>)
        (if (if unsigned? (> ab bb) (> (signed64 ab) (signed64 bb))) 1 0)]
       [(>=)
        (if (if unsigned? (>= ab bb) (>= (signed64 ab) (signed64 bb))) 1 0)]
       [(shl shr sar)
        (define shift-mask (if (= w 64) 63 (sub1 w)))
        (define count (bitwise-and bb shift-mask))
        (case op
          [(shl) (wrap-to-type type (to-u64 (arithmetic-shift ab count)))]
          [(shr) (wrap-to-type type (to-u64 (arithmetic-shift ab (- count))))]
          [(sar) (wrap-to-type
                  type
                  (to-u64 (arithmetic-shift (signed64 ab) (- count))))])]
       [else #f])]))

;; ---------------------------------------------------------------------------
;; operand/instruction rewriting within a block

(define (resolve-operand o aliases)
  (let loop ([o o] [fuel 32])
    (cond
      [(zero? fuel) o]
      [(vreg? o)
       (define id (vreg-id o))
       (define hit (hash-ref aliases id #f))
       (if hit (loop hit (sub1 fuel)) o)]
      [else o])))

(define (invalidate-aliases aliases defs)
  (if (null? defs)
      aliases
      (let ([def-mask (bitset-from-ids defs)])
        (for/hash ([(k v) (in-hash aliases)]
                   #:unless (or (bitset-member? def-mask k)
                                (and (vreg? v)
                                     (bitset-member? def-mask (vreg-id v)))))
          (values k v)))))

(define (rewrite-pure-instr inst aliases)
  ;; Returns (values new-inst new-aliases changed?).
  (define info (analyze-instr inst))
  (define defs (inst-info-defs info))
  (cond
    [(lir-const? inst)
     (define dst (lir-const-dst inst))
     (define aliases1 (invalidate-aliases aliases defs))
     (define aliases2
       (if (vreg? dst)
           (hash-set aliases1 (vreg-id dst) (imm (lir-const-value inst)))
           aliases1))
     (values inst aliases2 #f)]
    [(lir-mov? inst)
     (define dst (lir-mov-dst inst))
     (define src0 (lir-mov-src inst))
     (define src (resolve-operand src0 aliases))
     (define aliases1 (invalidate-aliases aliases defs))
     (cond
       [(and (vreg? dst) (vreg? src)
             (= (vreg-id dst) (vreg-id src)))
        (values #f aliases1 #t)]
       [(imm? src)
        (define inst1 (lir-const dst (imm-value src)))
        (define aliases2
          (if (vreg? dst)
              (hash-set aliases1 (vreg-id dst) src)
              aliases1))
        (values inst1 aliases2 #t)]
       [else
        (define inst1 (lir-mov dst src))
        (define aliases2
          (if (and (vreg? dst) (or (vreg? src) (imm? src)))
              (hash-set aliases1 (vreg-id dst) src)
              aliases1))
        (values inst1 aliases2 (not (equal? inst1 inst)))])]
    [(lir-unop? inst)
     (define dst (lir-unop-dst inst))
     (define src (resolve-operand (lir-unop-src inst) aliases))
     (define aliases1 (invalidate-aliases aliases defs))
     (define folded
       (and (imm? src)
            (fold-unop (lir-unop-op inst) (lir-unop-type inst)
                       (imm-value src))))
     (cond
       [folded
        (define inst1 (lir-const dst folded))
        (define aliases2
          (if (vreg? dst)
              (hash-set aliases1 (vreg-id dst) (imm folded))
              aliases1))
        (values inst1 aliases2 #t)]
       [else
        (define inst1 (lir-unop (lir-unop-op inst)
                                (lir-unop-type inst)
                                dst src))
        (values inst1 aliases1 (not (equal? inst1 inst)))])]
    [(lir-binop? inst)
     (define dst (lir-binop-dst inst))
     (define a (resolve-operand (lir-binop-a inst) aliases))
     (define b (resolve-operand (lir-binop-b inst) aliases))
     (define aliases1 (invalidate-aliases aliases defs))
     (define folded
       (and (imm? a) (imm? b)
            (fold-binop (lir-binop-op inst) (lir-binop-type inst)
                        (imm-value a) (imm-value b))))
     (cond
       [folded
        (define inst1 (lir-const dst folded))
        (define aliases2
          (if (vreg? dst)
              (hash-set aliases1 (vreg-id dst) (imm folded))
              aliases1))
        (values inst1 aliases2 #t)]
       [else
        (define inst1 (lir-binop (lir-binop-op inst)
                                 (lir-binop-type inst)
                                 dst a b))
        (values inst1 aliases1 (not (equal? inst1 inst)))])]
    ;; Other pure instructions (param/addr-of) only need def invalidation;
    ;; they have no value operands that benefit from constant propagation.
    [else
     (values inst (invalidate-aliases aliases defs) #f)]))

(define (rewrite-barrier-instr inst aliases)
  (cond
    [(lir-load? inst)
     (lir-load (lir-load-type inst)
               (lir-load-dst inst)
               (resolve-operand (lir-load-addr inst) aliases)
               (lir-load-offset inst))]
    [(lir-store? inst)
     (lir-store (lir-store-type inst)
                (resolve-operand (lir-store-value inst) aliases)
                (resolve-operand (lir-store-addr inst) aliases)
                (lir-store-offset inst))]
    [(lir-global-store? inst)
     (lir-global-store (lir-global-store-name inst)
                       (resolve-operand (lir-global-store-src inst) aliases))]
    [(lir-call? inst)
     (define args (lir-call-args inst))
     (lir-call (lir-call-dst inst)
               (lir-call-callee inst)
               (for/vector ([a (in-vector args)])
                 (resolve-operand a aliases)))]
    [else inst]))

(define (rewrite-instr inst aliases)
  (define info (analyze-instr inst))
  (cond
    [(info-pure? info)
     (rewrite-pure-instr inst aliases)]
    [(lir-asm? inst)
     ;; asm is an optimization barrier; leave instruction untouched.
     (values inst (hash) #f)]
    [else
     ;; load/store/global/call are barriers.  Resolve this instruction's own
     ;; operands first, then stop propagation across the barrier.
     (define inst1 (rewrite-barrier-instr inst aliases))
     (values inst1 (hash) (not (equal? inst1 inst)))]))

(define (eval-branch-op op a b)
  (define ua (to-u64 a))
  (define ub (to-u64 b))
  (case op
    [(beq) (= ua ub)]
    [(bne) (not (= ua ub))]
    [(blt) (< (signed64 ua) (signed64 ub))]
    [(bge) (>= (signed64 ua) (signed64 ub))]
    [(bltu) (< ua ub)]
    [(bgeu) (>= ua ub)]
    [else (error 'optimize "unknown branch op ~a" op)]))

(define (rewrite-term term aliases)
  (cond
    [(lir-branch? term)
     (define a (resolve-operand (lir-branch-a term) aliases))
     (define b (resolve-operand (lir-branch-b term) aliases))
     (define t (lir-branch-true-label term))
     (define f (lir-branch-false-label term))
     (cond
       [(eq? t f) (values (lir-jump t) #t)]
       [(and (imm? a) (imm? b))
        (define taken (eval-branch-op (lir-branch-op term)
                                      (imm-value a) (imm-value b)))
        (values (lir-jump (if taken t f)) #t)]
       [else
        (define term1 (lir-branch (lir-branch-op term) a b t f))
        (values term1 (not (equal? term1 term)))])]
    [(lir-ret? term)
     (define v (lir-ret-value term))
     (define v1 (and v (resolve-operand v aliases)))
     (define term1 (lir-ret v1))
     (values term1 (not (equal? term1 term)))]
    [(lir-tailcall? term)
     (define args (lir-tailcall-args term))
     (define args1
       (for/vector ([a (in-vector args)])
         (resolve-operand a aliases)))
     (define term1 (lir-tailcall (lir-tailcall-callee term) args1))
     (values term1 (not (equal? term1 term)))]
    [else
     (values term '())]))

(define (rewrite-function fn)
  (define any-changed? #f)
  (define blocks
    (for/vector ([b (in-vector (lir-function-blocks fn))])
      (define aliases (hash))
      (define instrs-rev '())
      (for ([inst (in-vector (lir-block-instrs b))])
        (define-values (inst1 aliases1 changed1?)
          (rewrite-instr inst aliases))
        (when changed1? (set! any-changed? #t))
        (set! aliases aliases1)
        (when inst1
          (set! instrs-rev (cons inst1 instrs-rev))))
      (define-values (term1 term-changed?)
        (rewrite-term (lir-block-term b) aliases))
      (when term-changed? (set! any-changed? #t))
      (lir-block (lir-block-label b)
                 (list->vector (reverse instrs-rev))
                 term1)))
  (values (lir-function (lir-function-name fn)
                        (lir-function-nparams fn)
                        (lir-function-ret fn)
                        (lir-function-nvregs fn)
                        blocks)
          any-changed?))

(define (prune-unreachable fn)
  (define blocks (lir-function-blocks fn))
  (define n (vector-length blocks))
  (define by-label (make-hash))
  (for ([b (in-vector blocks)] [i (in-naturals)])
    (hash-set! by-label (lir-block-label b) i))
  (define reachable (make-vector n #f))
  (define (mark i)
    (unless (vector-ref reachable i)
      (vector-set! reachable i #t)
      (for ([l (in-list (lir-term-succ-labels
                         (lir-block-term (vector-ref blocks i))))])
        (mark (hash-ref by-label l
                        (lambda ()
                          (error 'optimize "unknown block label ~a" l)))))))
  (mark 0)
  (define kept
    (for/vector ([b (in-vector blocks)] [i (in-naturals)]
                 #:when (vector-ref reachable i))
      b))
  (values (lir-function (lir-function-name fn)
                        (lir-function-nparams fn)
                        (lir-function-ret fn)
                        (lir-function-nvregs fn)
                        kept)
          (< (vector-length kept) n)))

(define (dce-function fn)
  (define liveness (analyze-liveness fn))
  (define changed? #f)
  (define blocks
    (for/vector ([b (in-vector (lir-function-blocks fn))] [bi (in-naturals)])
      (define instrs (lir-block-instrs b))
      (define m (vector-length instrs))
      (define kept-rev '())
      (for ([inst (in-vector instrs)] [ii (in-naturals)])
        (define info (liveness-item-info liveness bi ii))
        (define live-out (liveness-item-live-out liveness bi ii))
        (define remove?
          (and (info-pure? info)
               (not (inst-info-clique? info))
               (null? (inst-info-clobbers info))
               (let ([defs (inst-info-defs info)])
                 (or (null? defs)
                     (for/and ([d (in-list defs)])
                       (not (bitset-member? live-out d)))))))
        (if remove?
            (set! changed? #t)
            (set! kept-rev (cons inst kept-rev))))
      (lir-block (lir-block-label b)
                 (list->vector (reverse kept-rev))
                 (lir-block-term b))))
  (values (lir-function (lir-function-name fn)
                        (lir-function-nparams fn)
                        (lir-function-ret fn)
                        (lir-function-nvregs fn)
                        blocks)
          changed?))

(define (optimize-function fn)
  (let loop ([fn fn] [fuel 64])
    (if (zero? fuel)
        fn
        (let*-values ([(fn1 changed1?) (rewrite-function fn)]
                      [(fn2 changed2?) (prune-unreachable fn1)]
                      [(fn3 changed3?) (dce-function fn2)])
          (if (or changed1? changed2? changed3?)
              (loop fn3 (sub1 fuel))
              fn3)))))

(define (optimize-program program)
  (lir-program (lir-program-entry program)
               (for/vector ([f (in-vector (lir-program-functions program))])
                 (optimize-function f))
               (lir-program-globals program)))
