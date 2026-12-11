#lang racket/base

;; i-asm -> asm-region 的适配层。
;;
;; i-asm: (i-asm bind effects instrs)
;;   bind  : (vreg mode source type)
;;   instr : asm-instr(datum, src)，可能含 (fixed-reg vreg preg)
;;
;; 新 region:
;;   - fixed-reg 从指令流提升为 region 的 fixed 声明；
;;   - 其余 asm-instr 原样保留，datum 交给 effect / native 回调，src 保留到 native。

(provide i-asm->region)

(require racket/list
         racket/match
         "../bir/api.rkt"
         "model.rkt")

(define (i-asm->region id i)
  (define binds
    (for/list ([b (in-list (i-asm-bind i))])
      (match-define (list name mode source type) b)
      (ar-bind name mode source type)))
  (define-values (fixed instrs)
    (for/fold ([fixed '()] [instrs '()])
              ([ins (in-list (i-asm-instrs i))])
      (match (asm-instr-datum ins)
        [(list 'fixed-reg name preg)
         (values (cons (ar-fixed name preg) fixed) instrs)]
        [_ (values fixed (cons ins instrs))])))
  (ar-region id binds (reverse fixed) (i-asm-effects i) (reverse instrs) (i-asm-src i)))
