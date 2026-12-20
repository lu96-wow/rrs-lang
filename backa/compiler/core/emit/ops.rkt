#lang racket/base

;; Emitter helpers for arithmetic, constants, moves, and globals.

(provide emit-binop
         emit-cmp
         emit-norm
         emit-const
         emit-mov
         emit-global-get
         emit-global-set)

(require racket/list
         "memory.rkt"
         "../ir.rkt"
         "../asm.rkt"
         "../frame.rkt"
         "../registers.rkt"
         "../types.rkt")

(define (binop-mnemonic op)
  (case op
    [(add) 'add] [(sub) 'sub] [(*) 'mul] [(mul) 'mul]
    [(div) 'div] [(rem) 'rem] [(divu) 'divu] [(remu) 'remu]
    [(and) 'and] [(or) 'or] [(xor) 'xor]
    [(shl) 'sll] [(shr) 'srl] [(sar) 'sra]
    [else (errorf 'emit "unknown binop ~a" op)]))

(define (emit-binop op dst a b)
  (define d (preg! dst 'binop))
  (define-values (ia ra) (value->reg a 'x31))
  (define-values (ib rb) (value->reg b 'x30))
  (append ia ib (list (asm-insn (binop-mnemonic op) d ra rb))))

(define (emit-cmp cc dst a b)
  (define d (preg! dst 'cmp))
  (define-values (ia ra) (value->reg a 'x31))
  (define-values (ib rb) (value->reg b 'x30))
  (define seq
    (case cc
      [(eq) (list (asm-insn 'sub d ra rb) (asm-insn 'sltiu d d 1))]
      [(ne) (list (asm-insn 'sub d ra rb) (asm-insn 'sltu d 'x0 d))]
      [(lt) (list (asm-insn 'slt d ra rb))]
      [(ge) (list (asm-insn 'slt d ra rb) (asm-insn 'xori d d 1))]
      [(gt) (list (asm-insn 'slt d rb ra))]
      [(le) (list (asm-insn 'slt d rb ra) (asm-insn 'xori d d 1))]
      [(ltu) (list (asm-insn 'sltu d ra rb))]
      [(geu) (list (asm-insn 'sltu d ra rb) (asm-insn 'xori d d 1))]
      [(gtu) (list (asm-insn 'sltu d rb ra))]
      [(leu) (list (asm-insn 'sltu d rb ra) (asm-insn 'xori d d 1))]
      [else (errorf 'emit "unknown cmp ~a" cc)]))
  (append ia ib seq))

(define (emit-norm dst src t)
  (define d (preg! dst 'norm))
  (define s (preg! src 'norm))
  (unless (type-bnum? t)
    (errorf 'emit "norm expects bnum, got ~s" t))
  (define w (cadr t))
  (if (= w 64)
      (if (eq? d s) '() (list (asm-insn 'addi d s 0)))
      (let ([sh (- 64 w)])
        (list (asm-insn 'slli d s sh)
              (asm-insn (if (caddr t) 'srai 'srli) d d sh)))))

;; ---------------------------------------------------------------------------
;; constants, moves, globals

(define (emit-const fun layout dst src)
  (define (value-insns scratch)
    (cond
      [(core-operand-imm? src)
       (list (asm-insn 'li scratch (core-operand-imm-value src)))]
      [(core-operand-global? src)
       (list (asm-insn 'la scratch (asm-sym (core-operand-global-label src))))]
      [(core-operand-code? src)
       (list (asm-insn 'la scratch (asm-sym (core-operand-code-label src))))]
      [else (errorf 'emit "bad const source: ~a" src)]))
  (cond
    [(core-operand-preg? dst)
     (define d (core-operand-preg-name dst))
     (cond
       [(core-operand-imm? src)
        (list (asm-insn 'li d (core-operand-imm-value src)))]
       [else (value-insns d)])]
    [(core-operand-slot? dst)
     (define id (core-operand-slot-id dst))
     (define t (slot-type! fun id))
     (append (value-insns 'x31)
             (emit-store* layout t (core-s id) (core-i 0) (core-p 'x31)))]
    [else (errorf 'emit "bad const dst: ~a" dst)]))

(define (emit-mov fun layout dst src)
  (cond
    [(core-operand-preg? dst)
     (define d (core-operand-preg-name dst))
     (cond
       [(core-operand-preg? src)
        (define s (core-operand-preg-name src))
        (if (eq? d s) '() (list (asm-insn 'addi d s 0)))]
       [(core-operand-imm? src)
        (list (asm-insn 'li d (core-operand-imm-value src)))]
       [(core-operand-global? src)
        (list (asm-insn 'la d (asm-sym (core-operand-global-label src))))]
       [(core-operand-code? src)
        (list (asm-insn 'la d (asm-sym (core-operand-code-label src))))]
       [else (errorf 'emit "bad mov source: ~a" src)])]
    [(core-operand-slot? dst)
     (define id (core-operand-slot-id dst))
     (define t (slot-type! fun id))
     (define-values (pre r) (value->reg src 'x31))
     (append pre
             (emit-store* layout t (core-s id) (core-i 0) (core-p r)))]
    [else (errorf 'emit "bad mov dst: ~a" dst)]))

(define (global-type! globals label)
  (or (hash-ref globals label #f)
      (errorf 'emit "unknown global ~a" label)))

(define (emit-global-get layout globals dst global)
  (define t (global-type! globals (core-operand-global-label global)))
  (define d (preg! dst 'global-get))
  (append (list (asm-insn 'la 'x31
                          (asm-sym (core-operand-global-label global))))
          (emit-load* layout t (core-p d) (core-p 'x31) (core-i 0))))

(define (emit-global-set layout globals global src)
  (define t (global-type! globals (core-operand-global-label global)))
  (define-values (pre r) (operand->reg layout t src 'x29))
  (append pre
          (list (asm-insn 'la 'x31
                          (asm-sym (core-operand-global-label global))))
          (emit-store* layout t (core-p 'x31) (core-i 0) (core-p r))))

