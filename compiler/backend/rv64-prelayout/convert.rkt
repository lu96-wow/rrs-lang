#lang racket/base

;; Adapters between ordinary riscv-compiler asm items and typed pre-RA items.
;;
;; Static platform snippets (boot/halt/stack helpers) and any emitter fragment
;; that already emits concrete RV64 instructions can be lifted into pcode:
;;
;;   labels/align/pad        -> typed structural items
;;   short branch mnemonics  -> pbranch (relaxable before RA)
;;   (jal link target)       -> pjal   (relaxable before RA)
;;   other concrete items    -> pinstr
;;
;; Already-expanded long control forms are kept as concrete pinstr items: they
;; contain physical scratch/base registers and are not expected from the
;; pre-RA emitter.

(provide external-item->pitem
         external-items->pcode)

(require racket/list
         "../../../refs/racket-s-compiler/riscv/riscv-compiler/api.rkt"
         "ir.rkt")

(define short-branch-mnemonics
  '(beq bne blt bge bltu bgeu ble bleu bgt bgtu beqz bnez blez bgtz))

(define (path-or-error target item)
  (define p (normalize-path target))
  (unless p
    (error 'rv64-prelayout "invalid control target ~s in item ~s" target item))
  p)

(define (external-item->pitem item)
  (cond
    [(label-form? item)
     (plabel (label-path item))]
    [(and (pair? item) (eq? (car item) 'align))
     (palign (cadr item))]
    [(pad-form? item)
     (ppad (cadr item))]
    [(and (pair? item)
          (memq (car item) short-branch-mnemonics)
          (= (length item) 4))
     (define target (path-or-error (cadr item) item))
     (pbranch (car item) (caddr item) (cadddr item) target)]
    [(and (pair? item)
          (eq? (car item) 'branch-jal)
          (= (length item) 5))
     (define target (path-or-error (list-ref item 4) item))
     (pbranch-jal (cadr item) (caddr item) (cadddr item) target)]
    [(and (pair? item)
          (eq? (car item) 'jal)
          (= (length item) 3))
     (pjal (cadr item) (path-or-error (caddr item) item))]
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
