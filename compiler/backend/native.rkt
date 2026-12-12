#lang racket/base

;; native 指令行与 block 切分。MIR emit / source-map 共用。

(provide (struct-out native-line)
         segments->blocks)

(require "../core/api.rkt")

;; emit 内部的一条 native 指令：所属指令内的相对偏移 + datum + source。
(struct native-line (rel datum src) #:transparent)

;; 块切分：跳转目标必须是块头。
(define (segments->blocks entry-label instrs)
  (define (label-chain id) (append entry-label (list 'l id)))
  (define (mk head items) (cons 'block (cons (list head) items)))
  (define instrs*
    (if (and (pair? instrs) (i-label? (car instrs)))
        (cons (list 'jal 'x0 (label-chain (i-label-id (car instrs)))) instrs)
        instrs))
  (let loop ([is instrs*] [cur '()] [cur-head entry-label] [out '()])
    (cond
      [(null? is) (reverse (cons (mk cur-head (reverse cur)) out))]
      [(i-label? (car is))
       (loop (cdr is) '() (label-chain (i-label-id (car is)))
             (cons (mk cur-head (reverse cur)) out))]
      [else (loop (cdr is) (cons (car is) cur) cur-head out)])))
