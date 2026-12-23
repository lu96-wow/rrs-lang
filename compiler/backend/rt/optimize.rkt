#lang racket/base

;; Conservative LIR optimization before register allocation.
;;
;; Implemented here:
;;   - pure integer/bool constant folding for unop/binop/cast/mov/const;
;;   - same-block constant propagation through pure instructions;
;;   - constant/same-target branch simplification;
;;   - unreachable block pruning.
;;
;; Division/remainder by zero is never folded.  Non-pure instructions are
;; barriers for the local constant map.  srcloc fields are preserved.

(provide optimize-lir-program
         optimize-lir-function)

(require racket/list
         racket/vector
         "../../common/api.rkt"
         "../../lang/rt/types.rkt"
         "../../lang/rt/diagnostic.rkt"
         "ir.rkt"
         "analyzer.rkt"
         "liveness.rkt")

(define (opt-error fmt . args)
  (rt-error 'rt-optimize (apply format fmt args)
            (origin 'rt-optimize 'optimize #f)))

(define (int-type? t)
  (and (symbol? t) (memq t '(b8 b16 b32 b64 s8 s16 s32 s64)) #t))

(define (signed-type? t)
  (and (symbol? t) (memq t '(s8 s16 s32 s64)) #t))

(define (type-bits t)
  (case t
    [(bool b8 s8) 8]
    [(b16 s16) 16]
    [(b32 s32) 32]
    [(b64 s64 addr) 64]
    [else 64]))

(define (norm t v)
  (cond
    [(or (int-type? t) (eq? t 'bool))
     (if (eq? t 'bool)
         (if (zero? v) 0 1)
         (rt-normalize-int t v))]
    [else v]))

(define (wrap-bits bits v)
  (define mask (sub1 (arithmetic-shift 1 bits)))
  (bitwise-and v mask))

(define (sign-extend bits v)
  (define masked (wrap-bits bits v))
  (define sign (arithmetic-shift 1 (sub1 bits)))
  (if (>= masked sign) (- masked (arithmetic-shift 1 bits)) masked))

(define (eval-unop op t v)
  (case op
    [(neg) (norm t (- v))]
    [(bnot) (norm t (bitwise-xor v -1))]
    [(lnot) (if (zero? v) 1 0)]
    [else #f]))

(define (eval-binop op t a b)
  (define (arith r)
    (if (eq? t 'bool) (if (zero? r) 0 1) (norm t r)))
  (case op
    [(+) (arith (+ a b))]
    [(-) (arith (- a b))]
    [(*) (arith (* a b))]
    [(/) (if (zero? b) #f (arith (quotient a b)))]
    [(rem) (if (zero? b) #f (arith (remainder a b)))]
    [(band land) (arith (bitwise-and a b))]
    [(bor lor) (arith (bitwise-ior a b))]
    [(bxor) (arith (bitwise-xor a b))]
    [(shl)
     (define w (type-bits t))
     (define count (bitwise-and b (sub1 w)))
     (arith (arithmetic-shift a count))]
    [(shr)
     (define w (type-bits t))
     (define count (bitwise-and b (sub1 w)))
     (define raw (wrap-bits w a))
     (arith (arithmetic-shift raw (- count)))]
    [(sar)
     (define w (type-bits t))
     (define count (bitwise-and b (sub1 w)))
     (define raw
       (if (signed-type? t)
           (sign-extend w a)
           (wrap-bits w a)))
     (arith (arithmetic-shift raw (- count)))]
    [(=) (if (= a b) 1 0)]
    [(!=) (if (not (= a b)) 1 0)]
    [(<) (if (< a b) 1 0)]
    [(<=) (if (<= a b) 1 0)]
    [(>) (if (> a b) 1 0)]
    [(>=) (if (>= a b) 1 0)]
    [else #f]))

(define (eval-cast op src-t dst-t v)
  (cond
    [(eq? op 'truncate) (norm dst-t v)]
    [(eq? op 'zext)
     (define sw (type-bits src-t))
     (norm dst-t (wrap-bits sw v))]
    [(eq? op 'sext)
     (define sw (type-bits src-t))
     (norm dst-t (sign-extend sw v))]
    [(eq? op 'bitcast)
     ;; Equal width by check/lower contract.
     (if (int-type? dst-t) (norm dst-t v) v)]
    [else #f]))

(define (branch-cond-true? op a b)
  (case op
    [(beq) (= a b)]
    [(bne) (not (= a b))]
    [(blt) (< a b)]
    [(bge) (>= a b)]
    [(bltu) (< (wrap-bits 64 a) (wrap-bits 64 b))]
    [(bgeu) (>= (wrap-bits 64 a) (wrap-bits 64 b))]
    [else (opt-error "invalid branch op ~s" op)]))

(define (resolve-const o consts)
  (cond
    [(lir-imm? o) (lir-imm-value o)]
    [(lir-vreg? o) (hash-ref consts (lir-vreg-id o) #f)]
    [else #f]))

(define (dst-vreg-id dst)
  (and (lir-vreg? dst) (lir-vreg-id dst)))

(define (fold-instruction inst consts)
  ;; Returns (values new-inst consts')
  (define info (analyze-instr inst))
  (define pure? (info-pure? info))
  (define consts*
    (if pure?
        (let ([m (hash-copy consts)])
          (for ([d (in-list (inst-info-defs info))])
            (hash-remove! m d))
          m)
        (make-hash)))
  (cond
    [(lir-const? inst)
     (define d (dst-vreg-id (lir-const-dst inst)))
     (when d (hash-set! consts* d (lir-const-value inst)))
     (values inst consts*)]
    [(lir-mov? inst)
     (define v (resolve-const (lir-mov-src inst) consts))
     (cond
       [(and v (lir-vreg? (lir-mov-dst inst)))
        (define d (dst-vreg-id (lir-mov-dst inst)))
        (hash-set! consts* d v)
        (values (lir-const (lir-mov-dst inst) v (lir-mov-loc inst))
                consts*)]
       [else (values inst consts*)])]
    [(lir-unop? inst)
     (define v (resolve-const (lir-unop-src inst) consts))
     (define r (and v (eval-unop (lir-unop-op inst)
                                 (lir-unop-type inst) v)))
     (if r
         (begin
           (hash-set! consts* (dst-vreg-id (lir-unop-dst inst)) r)
           (values (lir-const (lir-unop-dst inst) r (lir-unop-loc inst))
                   consts*))
         (values inst consts*))]
    [(lir-binop? inst)
     (define a (resolve-const (lir-binop-a inst) consts))
     (define b (resolve-const (lir-binop-b inst) consts))
     (define r
       (and a b (eval-binop (lir-binop-op inst)
                            (lir-binop-type inst) a b)))
     (if r
         (begin
           (hash-set! consts* (dst-vreg-id (lir-binop-dst inst)) r)
           (values (lir-const (lir-binop-dst inst) r (lir-binop-loc inst))
                   consts*))
         (values inst consts*))]
    [(lir-cast? inst)
     (define v (resolve-const (lir-cast-src inst) consts))
     (define r
       (and v (eval-cast (lir-cast-op inst)
                         (lir-cast-src-type inst)
                         (lir-cast-dst-type inst) v)))
     (if r
         (begin
           (hash-set! consts* (dst-vreg-id (lir-cast-dst inst)) r)
           (values (lir-const (lir-cast-dst inst) r (lir-cast-loc inst))
                   consts*))
         (values inst consts*))]
    [else
     ;; Non-pure instruction: barrier, already cleared in consts*.
     (values inst consts*)]))

(define (fold-term term consts)
  (cond
    [(term-branch? term)
     (define a (resolve-const (term-branch-a term) consts))
     (define b (resolve-const (term-branch-b term) consts))
     (define tl (term-branch-true-label term))
     (define fl (term-branch-false-label term))
     (cond
       [(equal? tl fl) (term-jump tl (term-branch-loc term))]
       [(and a b)
        (if (branch-cond-true? (term-branch-op term) a b)
            (term-jump tl (term-branch-loc term))
            (term-jump fl (term-branch-loc term)))]
       [else term])]
    [else term]))

(define (prune-unreachable blocks)
  (define n (vector-length blocks))
  (if (zero? n)
      blocks
      (let ([label->i (make-hash)])
        (for ([b (in-vector blocks)] [i (in-naturals)])
          (hash-set! label->i (lir-block-label b) i))
        (define seen (make-vector n #f))
        (define (walk i)
          (unless (vector-ref seen i)
            (vector-set! seen i #t)
            (for ([s (in-list (terminator-successors
                               (lir-block-term (vector-ref blocks i))))])
              (walk (hash-ref label->i s
                              (lambda ()
                                (opt-error
                                 "branch/jump to unknown block ~a" s)))))))
        (walk 0)
        (for/vector ([b (in-vector blocks)] [i (in-naturals)]
                     #:when (vector-ref seen i))
          b))))

(define (remap-op o mapping)
  (cond
    [(lir-vreg? o)
     (define old (lir-vreg-id o))
     (define new (hash-ref mapping old
                           (lambda ()
                             (opt-error "unmapped vreg ~a" old))))
     (lir-vreg new)]
    [else o]))

(define (remap-op/opt o mapping)
  (and o (remap-op o mapping)))

(define (remap-call-arg a mapping)
  (cond
    [(lir-call-arg-raw? a)
     (lir-call-arg-raw (remap-op (lir-call-arg-raw-operand a) mapping)
                       (lir-call-arg-raw-type a)
                       (lir-call-arg-raw-width a)
                       (lir-call-arg-raw-align a)
                       (lir-call-arg-raw-index a))]
    [(lir-call-arg-aggregate? a)
     (lir-call-arg-aggregate
      (remap-op (lir-call-arg-aggregate-addr-operand a) mapping)
      (lir-call-arg-aggregate-type a)
      (lir-call-arg-aggregate-size a)
      (lir-call-arg-aggregate-align a)
      (lir-call-arg-aggregate-index a))]
    [else a]))

(define (remap-asm-desc desc mapping)
  (define binds
    (for/vector ([b (in-vector (lir-asm-descriptor-bindings desc))])
      (cond
        [(lir-asm-in? b)
         (lir-asm-in (remap-op (lir-asm-in-vreg b) mapping)
                     (lir-asm-in-asm-name b) (lir-asm-in-type b))]
        [(lir-asm-out? b)
         (lir-asm-out (remap-op (lir-asm-out-vreg b) mapping)
                      (lir-asm-out-asm-name b) (lir-asm-out-type b))]
        [(lir-asm-inout? b)
         (lir-asm-inout (remap-op (lir-asm-inout-vreg b) mapping)
                        (lir-asm-inout-asm-name b) (lir-asm-inout-type b))]
        [(lir-asm-temp? b)
         (lir-asm-temp (remap-op (lir-asm-temp-vreg b) mapping)
                       (lir-asm-temp-asm-name b) (lir-asm-temp-type b))]
        [else b])))
  (define fixed
    (for/vector ([fr (in-vector (lir-asm-descriptor-fixed desc))])
      (lir-asm-fixed (remap-op (lir-asm-fixed-vreg fr) mapping)
                     (lir-asm-fixed-preg fr))))
  (lir-asm-descriptor binds fixed
                      (lir-asm-descriptor-effects desc)
                      (lir-asm-descriptor-instrs desc)))

(define (remap-instr inst mapping)
  (cond
    [(lir-param? inst)
     (lir-param (remap-op (lir-param-dst inst) mapping)
                (lir-param-index inst) (lir-param-loc inst))]
    [(lir-const? inst)
     (lir-const (remap-op (lir-const-dst inst) mapping)
                (lir-const-value inst) (lir-const-loc inst))]
    [(lir-mov? inst)
     (lir-mov (remap-op (lir-mov-dst inst) mapping)
              (remap-op (lir-mov-src inst) mapping)
              (lir-mov-loc inst))]
    [(lir-unop? inst)
     (lir-unop (lir-unop-op inst) (lir-unop-type inst)
               (remap-op (lir-unop-dst inst) mapping)
               (remap-op (lir-unop-src inst) mapping)
               (lir-unop-loc inst))]
    [(lir-binop? inst)
     (lir-binop (lir-binop-op inst) (lir-binop-type inst)
                (remap-op (lir-binop-dst inst) mapping)
                (remap-op (lir-binop-a inst) mapping)
                (remap-op (lir-binop-b inst) mapping)
                (lir-binop-loc inst))]
    [(lir-cast? inst)
     (lir-cast (lir-cast-op inst) (lir-cast-src-type inst)
               (lir-cast-dst-type inst)
               (remap-op (lir-cast-dst inst) mapping)
               (remap-op (lir-cast-src inst) mapping)
               (lir-cast-loc inst))]
    [(lir-load? inst)
     (lir-load (lir-load-type inst)
               (remap-op (lir-load-dst inst) mapping)
               (remap-op (lir-load-addr inst) mapping)
               (lir-load-offset inst) (lir-load-loc inst))]
    [(lir-store? inst)
     (lir-store (lir-store-type inst)
                (remap-op (lir-store-value inst) mapping)
                (remap-op (lir-store-addr inst) mapping)
                (lir-store-offset inst) (lir-store-loc inst))]
    [(lir-global-load? inst)
     (lir-global-load (remap-op (lir-global-load-dst inst) mapping)
                      (lir-global-load-global inst)
                      (lir-global-load-type inst)
                      (lir-global-load-loc inst))]
    [(lir-global-store? inst)
     (lir-global-store (lir-global-store-global inst)
                       (remap-op (lir-global-store-value inst) mapping)
                       (lir-global-store-type inst)
                       (lir-global-store-loc inst))]
    [(lir-addr-of? inst)
     (lir-addr-of (remap-op (lir-addr-of-dst inst) mapping)
                  (remap-op (lir-addr-of-target inst) mapping)
                  (lir-addr-of-loc inst))]
    [(lir-copy-bytes? inst)
     (lir-copy-bytes (remap-op (lir-copy-bytes-dst-addr inst) mapping)
                     (remap-op (lir-copy-bytes-src-addr inst) mapping)
                     (lir-copy-bytes-size inst)
                     (lir-copy-bytes-loc inst))]
    [(lir-zero-bytes? inst)
     (lir-zero-bytes (remap-op (lir-zero-bytes-dst-addr inst) mapping)
                     (lir-zero-bytes-size inst)
                     (lir-zero-bytes-loc inst))]
    [(lir-call? inst)
     (lir-call (remap-op/opt (lir-call-dst inst) mapping)
               (lir-call-callee inst)
               (for/vector ([a (in-vector (lir-call-args inst))])
                 (remap-call-arg a mapping))
               (remap-op/opt (lir-call-sret inst) mapping)
               (lir-call-loc inst))]
    [(lir-call-ptr? inst)
     (lir-call-ptr (remap-op/opt (lir-call-ptr-dst inst) mapping)
                   (remap-op (lir-call-ptr-target inst) mapping)
                   (lir-call-ptr-sig inst)
                   (for/vector ([a (in-vector (lir-call-ptr-args inst))])
                     (remap-call-arg a mapping))
                   (remap-op/opt (lir-call-ptr-sret inst) mapping)
                   (lir-call-ptr-loc inst))]
    [(lir-asm? inst)
     (lir-asm (remap-asm-desc (lir-asm-desc inst) mapping)
              (lir-asm-loc inst))]
    [else inst]))

(define (remap-term term mapping)
  (cond
    [(term-branch? term)
     (term-branch (term-branch-op term)
                  (remap-op (term-branch-a term) mapping)
                  (remap-op (term-branch-b term) mapping)
                  (term-branch-true-label term)
                  (term-branch-false-label term)
                  (term-branch-loc term))]
    [(term-ret? term)
     (term-ret (remap-op/opt (term-ret-value term) mapping)
               (term-ret-loc term))]
    [(term-tailcall? term)
     (term-tailcall (term-tailcall-callee term)
                    (for/vector ([a (in-vector (term-tailcall-args term))])
                      (remap-call-arg a mapping))
                    (remap-op/opt (term-tailcall-sret term) mapping)
                    (term-tailcall-loc term))]
    [(term-tailcall-ptr? term)
     (term-tailcall-ptr (remap-op (term-tailcall-ptr-target term) mapping)
                        (term-tailcall-ptr-sig term)
                        (for/vector
                         ([a (in-vector (term-tailcall-ptr-args term))])
                          (remap-call-arg a mapping))
                        (remap-op/opt (term-tailcall-ptr-sret term) mapping)
                        (term-tailcall-ptr-loc term))]
    [else term]))

(define (compact-vregs blocks)
  (define used (make-hash))
  (for ([b (in-vector blocks)])
    (for ([inst (in-vector (lir-block-instrs b))])
      (define info (analyze-instr inst))
      (for ([v (in-list (inst-info-all-vregs info))])
        (hash-set! used v #t)))
    (define tinfo (analyze-term (lir-block-term b)))
    (for ([v (in-list (inst-info-all-vregs tinfo))])
      (hash-set! used v #t)))
  (define old-ids (sort (hash-keys used) <))
  (define mapping (make-hash))
  (for ([id (in-list old-ids)] [i (in-naturals)])
    (hash-set! mapping id i))
  (define new-blocks
    (for/vector ([b (in-vector blocks)])
      (lir-block (lir-block-label b)
                 (for/vector ([inst (in-vector (lir-block-instrs b))])
                   (remap-instr inst mapping))
                 (remap-term (lir-block-term b) mapping))))
  (values new-blocks (length old-ids)))

(define (make-lir-function-like fn blocks)
  (lir-function (lir-function-name fn)
                (lir-function-nparams fn)
                (lir-function-ret-type fn)
                (lir-function-nvregs fn)
                (lir-function-slots fn)
                (lir-function-sret-param? fn)
                blocks
                (lir-function-loc fn)))

;; Remove pure instructions whose defined vregs are dead.  Iterate because
;; removing one dead instruction can make its pure producers dead as well.
(define (eliminate-dead-pure fn)
  (let loop ([cur fn])
    (define lives (analyze-liveness cur))
    (define changed? #f)
    (define new-blocks
      (for/vector ([b (in-vector (lir-function-blocks cur))]
                   [bi (in-naturals)])
        (define kept-rev '())
        (for ([inst (in-vector (lir-block-instrs b))]
              [ii (in-naturals)])
          (define info (analyze-instr inst))
          (define defs (inst-info-defs info))
          (define live-out (liveness-item-live-out lives bi ii))
          (define dead?
            (and (info-pure? info)
                 (pair? defs)
                 (for/and ([d (in-list defs)])
                   (not (bitset-member? live-out d)))))
          (if dead?
              (set! changed? #t)
              (set! kept-rev (cons inst kept-rev))))
        (lir-block (lir-block-label b)
                   (list->vector (reverse kept-rev))
                   (lir-block-term b))))
    (if changed?
        (loop (make-lir-function-like cur new-blocks))
        cur)))

(define (optimize-lir-function fn)
  (define new-blocks
    (for/vector ([b (in-vector (lir-function-blocks fn))])
      (define consts (make-hash))
      (define new-instrs '())
      (for ([inst (in-vector (lir-block-instrs b))])
        (define-values (new-i next-consts) (fold-instruction inst consts))
        (set! consts next-consts)
        (set! new-instrs (cons new-i new-instrs)))
      (define term (fold-term (lir-block-term b) consts))
      (lir-block (lir-block-label b)
                 (list->vector (reverse new-instrs))
                 term)))
  (define pruned (prune-unreachable new-blocks))
  (define after-dce
    (lir-function-blocks
     (eliminate-dead-pure (make-lir-function-like fn pruned))))
  (define-values (compact-blocks nvregs) (compact-vregs after-dce))
  (lir-function (lir-function-name fn)
                (lir-function-nparams fn)
                (lir-function-ret-type fn)
                nvregs
                (lir-function-slots fn)
                (lir-function-sret-param? fn)
                compact-blocks
                (lir-function-loc fn)))

(define (optimize-lir-program program)
  (unless (lir-program? program)
    (opt-error "expected lir-program, got ~s" program))
  (lir-program (lir-program-entry program)
               (for/vector ([fn (in-vector (lir-program-functions program))])
                 (optimize-lir-function fn))
               (lir-program-globals program)))
