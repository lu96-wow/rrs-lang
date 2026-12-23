#lang racket/base

;; Vreg remapping and compaction shared by lowering and LIR optimization.
;;
;; Both passes can leave gaps in the dense 0..nvregs-1 vreg namespace after
;; removing unreachable code or dead definitions.  This module remaps every
;; vreg occurrence in reachable blocks (instructions, terminators, call args
;; and asm descriptors) to a dense namespace while preserving deterministic
;; order and all non-vreg fields such as source locations.

(provide compact-lir-vregs)

(require racket/list
         racket/vector
         "../../common/api.rkt"
         "../../lang/rt/diagnostic.rkt"
         "ir.rkt"
         "analyzer.rkt")

(define (vreg-remap-error who old-id)
  (rt-error who
            (format "unmapped vreg ~a during compaction" old-id)
            (origin who 'vreg-compaction #f)))

(define (remap-operand o mapping who)
  (if (lir-vreg? o)
      (let ([old-id (lir-vreg-id o)])
        (lir-vreg (hash-ref mapping old-id
                            (lambda () (vreg-remap-error who old-id)))))
      o))

(define (remap-operand/opt o mapping who)
  (and o (remap-operand o mapping who)))

(define (remap-call-arg arg mapping who)
  (cond
    [(lir-call-arg-raw? arg)
     (lir-call-arg-raw
      (remap-operand (lir-call-arg-raw-operand arg) mapping who)
      (lir-call-arg-raw-type arg)
      (lir-call-arg-raw-width arg)
      (lir-call-arg-raw-align arg)
      (lir-call-arg-raw-index arg))]
    [(lir-call-arg-aggregate? arg)
     (lir-call-arg-aggregate
      (remap-operand (lir-call-arg-aggregate-addr-operand arg) mapping who)
      (lir-call-arg-aggregate-type arg)
      (lir-call-arg-aggregate-size arg)
      (lir-call-arg-aggregate-align arg)
      (lir-call-arg-aggregate-index arg))]
    [else arg]))

(define (remap-call-args args mapping who)
  (for/vector ([arg (in-vector args)])
    (remap-call-arg arg mapping who)))

(define (remap-asm-binding b mapping who)
  (cond
    [(lir-asm-in? b)
     (lir-asm-in (remap-operand (lir-asm-in-vreg b) mapping who)
                 (lir-asm-in-asm-name b)
                 (lir-asm-in-type b))]
    [(lir-asm-out? b)
     (lir-asm-out (remap-operand (lir-asm-out-vreg b) mapping who)
                  (lir-asm-out-asm-name b)
                  (lir-asm-out-type b))]
    [(lir-asm-inout? b)
     (lir-asm-inout (remap-operand (lir-asm-inout-vreg b) mapping who)
                    (lir-asm-inout-asm-name b)
                    (lir-asm-inout-type b))]
    [(lir-asm-temp? b)
     (lir-asm-temp (remap-operand (lir-asm-temp-vreg b) mapping who)
                   (lir-asm-temp-asm-name b)
                   (lir-asm-temp-type b))]
    [else b]))

(define (remap-asm-desc desc mapping who)
  (define binds
    (for/vector ([b (in-vector (lir-asm-descriptor-bindings desc))])
      (remap-asm-binding b mapping who)))
  (define fixed
    (for/vector ([fr (in-vector (lir-asm-descriptor-fixed desc))])
      (lir-asm-fixed (remap-operand (lir-asm-fixed-vreg fr) mapping who)
                     (lir-asm-fixed-preg fr))))
  (lir-asm-descriptor binds fixed
                      (lir-asm-descriptor-effects desc)
                      (lir-asm-descriptor-instrs desc)))

(define (remap-instr inst mapping who)
  (cond
    [(lir-param? inst)
     (lir-param (remap-operand (lir-param-dst inst) mapping who)
                (lir-param-index inst) (lir-param-loc inst))]
    [(lir-const? inst)
     (lir-const (remap-operand (lir-const-dst inst) mapping who)
                (lir-const-value inst) (lir-const-loc inst))]
    [(lir-mov? inst)
     (lir-mov (remap-operand (lir-mov-dst inst) mapping who)
              (remap-operand (lir-mov-src inst) mapping who)
              (lir-mov-loc inst))]
    [(lir-unop? inst)
     (lir-unop (lir-unop-op inst) (lir-unop-type inst)
               (remap-operand (lir-unop-dst inst) mapping who)
               (remap-operand (lir-unop-src inst) mapping who)
               (lir-unop-loc inst))]
    [(lir-binop? inst)
     (lir-binop (lir-binop-op inst) (lir-binop-type inst)
                (remap-operand (lir-binop-dst inst) mapping who)
                (remap-operand (lir-binop-a inst) mapping who)
                (remap-operand (lir-binop-b inst) mapping who)
                (lir-binop-loc inst))]
    [(lir-cast? inst)
     (lir-cast (lir-cast-op inst) (lir-cast-src-type inst)
               (lir-cast-dst-type inst)
               (remap-operand (lir-cast-dst inst) mapping who)
               (remap-operand (lir-cast-src inst) mapping who)
               (lir-cast-loc inst))]
    [(lir-load? inst)
     (lir-load (lir-load-type inst)
               (remap-operand (lir-load-dst inst) mapping who)
               (remap-operand (lir-load-addr inst) mapping who)
               (lir-load-offset inst) (lir-load-loc inst))]
    [(lir-store? inst)
     (lir-store (lir-store-type inst)
                (remap-operand (lir-store-value inst) mapping who)
                (remap-operand (lir-store-addr inst) mapping who)
                (lir-store-offset inst) (lir-store-loc inst))]
    [(lir-global-load? inst)
     (lir-global-load (remap-operand (lir-global-load-dst inst) mapping who)
                      (lir-global-load-global inst)
                      (lir-global-load-type inst)
                      (lir-global-load-loc inst))]
    [(lir-global-store? inst)
     (lir-global-store (lir-global-store-global inst)
                       (remap-operand (lir-global-store-value inst) mapping who)
                       (lir-global-store-type inst)
                       (lir-global-store-loc inst))]
    [(lir-addr-of? inst)
     (lir-addr-of (remap-operand (lir-addr-of-dst inst) mapping who)
                  (remap-operand (lir-addr-of-target inst) mapping who)
                  (lir-addr-of-loc inst))]
    [(lir-copy-bytes? inst)
     (lir-copy-bytes (remap-operand (lir-copy-bytes-dst-addr inst) mapping who)
                     (remap-operand (lir-copy-bytes-src-addr inst) mapping who)
                     (lir-copy-bytes-size inst)
                     (lir-copy-bytes-loc inst))]
    [(lir-zero-bytes? inst)
     (lir-zero-bytes (remap-operand (lir-zero-bytes-dst-addr inst) mapping who)
                     (lir-zero-bytes-size inst)
                     (lir-zero-bytes-loc inst))]
    [(lir-call? inst)
     (lir-call (remap-operand/opt (lir-call-dst inst) mapping who)
               (lir-call-callee inst)
               (remap-call-args (lir-call-args inst) mapping who)
               (remap-operand/opt (lir-call-sret inst) mapping who)
               (lir-call-loc inst))]
    [(lir-call-ptr? inst)
     (lir-call-ptr (remap-operand/opt (lir-call-ptr-dst inst) mapping who)
                   (remap-operand (lir-call-ptr-target inst) mapping who)
                   (lir-call-ptr-sig inst)
                   (remap-call-args (lir-call-ptr-args inst) mapping who)
                   (remap-operand/opt (lir-call-ptr-sret inst) mapping who)
                   (lir-call-ptr-loc inst))]
    [(lir-asm? inst)
     (lir-asm (remap-asm-desc (lir-asm-desc inst) mapping who)
              (lir-asm-loc inst))]
    [else inst]))

(define (remap-term term mapping who)
  (cond
    [(term-branch? term)
     (term-branch (term-branch-op term)
                  (remap-operand (term-branch-a term) mapping who)
                  (remap-operand (term-branch-b term) mapping who)
                  (term-branch-true-label term)
                  (term-branch-false-label term)
                  (term-branch-loc term))]
    [(term-ret? term)
     (term-ret (remap-operand/opt (term-ret-value term) mapping who)
               (term-ret-loc term))]
    [(term-tailcall? term)
     (term-tailcall (term-tailcall-callee term)
                    (remap-call-args (term-tailcall-args term) mapping who)
                    (remap-operand/opt (term-tailcall-sret term) mapping who)
                    (term-tailcall-loc term))]
    [(term-tailcall-ptr? term)
     (term-tailcall-ptr
      (remap-operand (term-tailcall-ptr-target term) mapping who)
      (term-tailcall-ptr-sig term)
      (remap-call-args (term-tailcall-ptr-args term) mapping who)
      (remap-operand/opt (term-tailcall-ptr-sret term) mapping who)
      (term-tailcall-ptr-loc term))]
    [else term]))

;; Collect every vreg mentioned by analyzer (uses, defs, fixed asm bindings,
;; etc.), map old ids to 0..n-1 in ascending order, and rewrite all blocks.
;; Returns (values new-blocks nvregs).
(define (compact-lir-vregs blocks [who 'rt-vreg-compact])
  (define used (make-hash))
  (for ([b (in-vector blocks)])
    (for ([inst (in-vector (lir-block-instrs b))])
      (for ([v (in-list (inst-info-all-vregs (analyze-instr inst)))])
        (hash-set! used v #t)))
    (for ([v (in-list (inst-info-all-vregs (analyze-term (lir-block-term b))))])
      (hash-set! used v #t)))
  (define old-ids (sort (hash-keys used) <))
  (define mapping (make-hash))
  (for ([id (in-list old-ids)] [new-id (in-naturals)])
    (hash-set! mapping id new-id))
  (define new-blocks
    (for/vector ([b (in-vector blocks)])
      (lir-block (lir-block-label b)
                 (for/vector ([inst (in-vector (lir-block-instrs b))])
                   (remap-instr inst mapping who))
                 (remap-term (lir-block-term b) mapping who))))
  (values new-blocks (length old-ids)))
