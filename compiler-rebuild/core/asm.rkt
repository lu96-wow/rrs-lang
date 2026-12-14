#lang racket/base

(require racket/list)

;; Assembly as printable s-exp data.
;;
;;   (asm (item ...))
;;   (label name)
;;   (insn mnemonic operand ...)
;;   (raw datum src)          ; inline asm native instruction, already in
;;                            ; native operand order with pregs substituted
;;
;; Operands are:
;;   preg symbol        x8, x27, ...
;;   integer            immediate
;;   (sym label)        code/data/layout label
;;
;; The encoder/image layer resolves labels and pseudo instructions (`li`,
;; `la`, `j`).

(provide asm?
         make-asm
         asm-items
         asm-label
         asm-label?
         asm-label-name
         asm-insn
         asm-insn?
         asm-insn-mnemonic
         asm-insn-operands
         asm-sym
         asm-sym?
         asm-sym-label
         asm-raw
         asm-raw?
         asm-raw-datum
         asm-raw-src
         asm->datum)

(define (tagged? x tag) (and (pair? x) (eq? (car x) tag)))

(define (asm? x) (tagged? x 'asm))
(define (make-asm items) (list 'asm items))
(define (asm-items a)
  (unless (asm? a) (raise-argument-error 'asm-items "asm?" a))
  (cadr a))

(define (asm-label name) (list 'label name))
(define (asm-label? x) (tagged? x 'label))
(define (asm-label-name l) (cadr l))

(define (asm-insn mnemonic . operands)
  (cons 'insn (cons mnemonic operands)))
(define (asm-insn? x) (tagged? x 'insn))
(define (asm-insn-mnemonic i) (cadr i))
(define (asm-insn-operands i) (cddr i))

(define (asm-sym label) (list 'sym label))
(define (asm-sym? x) (tagged? x 'sym))
(define (asm-sym-label x) (cadr x))

(define (asm-raw datum src) (list 'raw datum src))
(define (asm-raw? x) (tagged? x 'raw))
(define (asm-raw-datum x) (cadr x))
(define (asm-raw-src x) (caddr x))

(define (asm->datum a) a)
