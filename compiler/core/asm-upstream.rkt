#lang racket/base

;; Our asm s-exp -> riscv-compiler program items + item sizes.
;;
;; This is the single conversion boundary between compiler-rebuild's asm data
;; and the upstream RISC-V compiler input shapes.  It knows both the short
;; forms emitted by `emit.rkt` and the explicit long forms selected by
;; `relax.rkt`:
;;
;;   (j ...)                              -> (jal x0 L)
;;   (beq rs1 rs2 (sym L))               -> (beq L rs1 rs2)
;;   (branch-jal cond rs1 rs2 (sym L))   -> (branch-jal cond rs1 rs2 L)
;;   (branch-auipc-jalr tmp cond rs1 rs2 (sym L))
;;                                       -> (branch-auipc-jalr tmp cond rs1 rs2 L)
;;   (jump-auipc-jalr link base (sym L)) -> (jump-auipc-jalr link base L)

(provide asm-label-chain
         asm-label->upstream
         asm-insn->upstream
         asm-item->upstream
         asm-items->program-items
         asm-item-size
         asm-items-size)

(require racket/list
         "asm.rkt"
         "riscv-api.rkt")

;; ---------------------------------------------------------------------------
;; labels

(define (asm-label-chain x)
  (cond
    [(symbol? x) (list x)]
    [(string? x) (list x)]
    [(exact-integer? x) (list x)]
    [(pair? x) (append* (map asm-label-chain x))]
    [else (raise-arguments-error 'asm-label-chain
                                 "bad label component" "label" x)]))

(define (asm-label->upstream it)
  (cons 'label (asm-label-chain (asm-label-name it))))

;; ---------------------------------------------------------------------------
;; instructions

(define (target-chain who operand)
  (unless (asm-sym? operand)
    (raise-arguments-error who "branch/jump target must be (sym label)"
                           "operand" operand))
  (asm-label-chain (asm-sym-label operand)))

(define (asm-insn->upstream it)
  (define op (asm-insn-mnemonic it))
  (define ops (asm-insn-operands it))
  (case op
    [(li) (list 'li (car ops) (cadr ops))]
    [(la)
     (list 'la-pcrel (car ops) (target-chain 'asm-insn->upstream (cadr ops)))]
    [(j)
     (unless (= 1 (length ops))
       (raise-arguments-error 'asm-insn->upstream "j expects one target"
                              "insn" it))
     (list 'jal 'x0 (target-chain 'asm-insn->upstream (car ops)))]
    [(beq bne blt bge bltu bgeu)
     (unless (= 3 (length ops))
       (raise-arguments-error 'asm-insn->upstream
                              "branch expects rs1 rs2 target"
                              "insn" it))
     (list op
           (target-chain 'asm-insn->upstream (caddr ops))
           (car ops)
           (cadr ops))]
    [(branch-jal)
     (unless (= 4 (length ops))
       (raise-arguments-error 'asm-insn->upstream
                              "branch-jal expects cond rs1 rs2 target"
                              "insn" it))
     (list 'branch-jal
           (car ops) (cadr ops) (caddr ops)
           (target-chain 'asm-insn->upstream (cadddr ops)))]
    [(branch-auipc-jalr)
     (unless (= 5 (length ops))
       (raise-arguments-error 'asm-insn->upstream
                              "branch-auipc-jalr expects tmp cond rs1 rs2 target"
                              "insn" it))
     (list 'branch-auipc-jalr
           (car ops) (cadr ops) (caddr ops) (cadddr ops)
           (target-chain 'asm-insn->upstream (list-ref ops 4)))]
    [(jump-auipc-jalr)
     (unless (= 3 (length ops))
       (raise-arguments-error 'asm-insn->upstream
                              "jump-auipc-jalr expects link base target"
                              "insn" it))
     (list 'jump-auipc-jalr
           (car ops) (cadr ops)
           (target-chain 'asm-insn->upstream (caddr ops)))]
    [(sb sh sw sd)
     ;; our order: (src base off); native: (off base src)
     (list op (caddr ops) (cadr ops) (car ops))]
    [else
     (cons op ops)]))

(define (asm-item->upstream it)
  (cond
    [(asm-label? it) (asm-label->upstream it)]
    [(asm-insn? it) (asm-insn->upstream it)]
    ;; inline asm keeps native order and is handed upstream unchanged
    [(asm-raw? it) (asm-raw-datum it)]
    [else (raise-arguments-error 'asm-item->upstream "bad asm item"
                                 "item" it)]))

(define (asm-items->program-items items)
  (for/list ([it (in-list items)]) (asm-item->upstream it)))

;; ---------------------------------------------------------------------------
;; sizes

;; Uses the upstream size authority so relaxation and layout agree on every
;; form, including `li` whose size depends on the immediate value.

(define (asm-item-size it)
  (cond
    [(asm-label? it) 0]
    [(asm-insn? it) (riscv-instruction-size (asm-insn->upstream it))]
    [(asm-raw? it) (riscv-instruction-size (asm-raw-datum it))]
    [else (raise-arguments-error 'asm-item-size "bad asm item" "item" it)]))

(define (asm-items-size items)
  (for/sum ([it (in-list items)]) (asm-item-size it)))
