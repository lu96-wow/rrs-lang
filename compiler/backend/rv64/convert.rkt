#lang racket/base

;; Adapters between ordinary riscv-compiler asm items and typed pre-RA items.
;;
;; Static platform snippets (boot/halt/stack helpers) and any emitter fragment
;; that already emits concrete RV64 instructions can be lifted into pcode:
;;
;;   labels/align/pad        -> typed structural items
;;   short branch mnemonics  -> pbranch (relaxable before RA)
;;   (j zero target)         -> pjump  (relaxable non-returning jump)
;;   (jal zero target)       -> pjump  (relaxable non-returning jump)
;;   (jalr zero reg 0)       -> pjump-indirect (returns/tail jumps/resumes)
;;   other concrete items    -> pinstr
;;
;; Control transfers and calls must use the explicit typed forms.  In
;; particular:
;;   - non-zero-link jal / jalr are calls and are rejected here (emitters must
;;     use pcall / pcall-indirect so the call barrier is visible to L5);
;;   - pre-relaxed long control forms are rejected (relaxation owns them);
;;   - unknown branch/jump/indirect control forms are rejected rather than
;;     silently hidden in pinstr.

(provide external-item->pitem
         external-items->pcode)

(require racket/list
         "../../../refs/racket-s-compiler/riscv/riscv-compiler/api.rkt"
         "ir.rkt")

(define short-branch-mnemonics
  '(beq bne blt bge bltu bgeu ble bleu bgt bgtu beqz bnez blez bgtz))

(define pre-relaxed-control-mnemonics
  '(branch-jal branch-auipc-jalr jump-auipc-jalr))

(define unsupported-control-mnemonics
  '(ret call tail c.beqz c.bnez c.j c.jal c.jr c.jalr))

(define (path-or-error target item)
  (define p (normalize-path target))
  (unless p
    (error 'rv64-backend "invalid control target ~s in item ~s" target item))
  p)

(define (control-error item why)
  (error 'rv64-backend "unsupported control item ~s: ~a" item why))

(define (external-item->pitem item)
  (cond
    [(label-form? item)
     (plabel (label-path item))]
    [(and (pair? item) (eq? (car item) 'align))
     (palign (cadr item))]
    [(pad-form? item)
     (ppad (cadr item))]

    ;; --- control transfers: every encoding must become typed pcode --------
    [(and (pair? item)
          (memq (car item) short-branch-mnemonics))
     (unless (= (length item) 4)
       (control-error item "short branch must have 4 fields"))
     (define target (path-or-error (cadr item) item))
     (pbranch (car item) (caddr item) (cadddr item) target)]
    [(and (pair? item)
          (branch-instruction? item)
          (not (memq (car item) short-branch-mnemonics)))
     (cond
       [(memq (car item) pre-relaxed-control-mnemonics)
        (control-error item "pre-relaxed control form; emitter must emit short forms")]
       [else
        (control-error item "unknown or unsupported branch form")])]

    [(and (pair? item) (jump-instruction? item))
     (case (car item)
       [(jal)
        (unless (= (length item) 3)
          (control-error item "jal shape must be (jal rd target)"))
        (define link (cadr item))
        (unless (zero-register? link)
          (control-error item "direct call with non-zero link must be emitted as pcall"))
        (pjump (path-or-error (caddr item) item))]
       [(j)
        (unless (= (length item) 2)
          (control-error item "j shape must be (j target)"))
        (pjump (path-or-error (cadr item) item))]
       [else
        (if (memq (car item) pre-relaxed-control-mnemonics)
            (control-error item "pre-relaxed control form; emitter must emit short forms")
            (control-error item "unknown or unsupported jump form"))])]

    [(and (pair? item) (indirect-instruction? item))
     (case (car item)
       [(jalr)
        (unless (= (length item) 4)
          (control-error item "jalr shape must be (jalr rd rs1 0)"))
        (define link (cadr item))
        (define base (caddr item))
        (define imm (cadddr item))
        (unless (zero-register? link)
          (control-error item "indirect call with non-zero link must be emitted as pcall-indirect"))
        (unless (and (exact-integer? imm) (zero? imm))
          (control-error item "nonzero jalr offset is not representable as pjump-indirect"))
        (unless (symbol? base)
          (control-error item "jalr base must be a physical register symbol"))
        (pjump-indirect base #f)]
       [(jr)
        (unless (= (length item) 2)
          (control-error item "jr shape must be (jr rs1)"))
        (define base (cadr item))
        (unless (symbol? base)
          (control-error item "jr base must be a physical register symbol"))
        (pjump-indirect base #f)]
       [else
        (control-error item "unknown or unsupported indirect control form")])]

    [(and (pair? item)
          (memq (car item) unsupported-control-mnemonics))
     (control-error item "control form must use typed pcode control/call items")]

    [else
     (pinstr item)]))

(define (external-items->pcode items)
  ;; External layout needs at least one block-head label to place a code block.
  ;; Promote leading labels in a raw fragment to the pblock head; labels later
  ;; in the stream remain inner plabel items.
  (define pitems (for/list ([it (in-list items)]) (external-item->pitem it)))
  (define-values (heads rest)
    (let loop ([xs pitems] [acc '()])
      (cond
        [(and (pair? xs) (plabel? (car xs)))
         (loop (cdr xs) (cons (plabel-path (car xs)) acc))]
        [else (values (reverse acc) xs)])))
  (pcode (list (pblock heads rest)) '()))
