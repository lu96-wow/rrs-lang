#lang racket/base

;; asm region 的预分配阶段：只做校验。
;;
;; 产出 checked region：binds/fixed/effects/raw instrs/end-live 都是纯数据。
;; liveness 由 liveness/linearize + cfg 统一处理；分配由 regalloc 处理。
;; 这一层不做 liveness、不分配颜色。

(provide (struct-out asm-preparation)
         prepare-asm-regions
         i-asm->region)

(require racket/list
         racket/match
         "../common/api.rkt"
         "../core/api.rkt"
         "region-model.rkt"
         "validate.rkt")

;; checked  : hash (eq?) i-asm -> ar-checked-region
;; by-id    : hash region-id -> i-asm
;; order    : (listof i-asm)，BIR 源码顺序，保证确定性
(struct asm-preparation (checked by-id order) #:transparent)

;; i-asm -> asm-region 适配：fixed-reg 从指令流提升为 region 声明。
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

(define (prepare-asm-regions m
                              #:effects [effect-fn default-effect-tags]
                              #:physical-register? [physical-register? (lambda (_x) #f)]
                              #:normalize-preg [normalize values])
  (define checked (make-hasheq))
  (define by-id (make-hash))
  (define order '())
  (for ([c (in-list (bir-module-codes m))])
    (for ([b (in-list (bir-code-blocks c))])
      (for ([i (in-list (bir-block-instrs b))]
            [idx (in-naturals)]
            #:when (i-asm? i))
        (define id (list (bir-code-label c) (bir-block-label b) idx))
        (define r (i-asm->region id i))
        (define cr (validate-region r
                                    #:effects effect-fn
                                    #:physical-register? physical-register?
                                    #:normalize-preg normalize))
        (hash-set! checked i cr)
        (hash-set! by-id id i)
        (set! order (cons i order)))))
  (asm-preparation checked by-id (reverse order)))
