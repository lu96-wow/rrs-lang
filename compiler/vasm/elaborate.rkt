#lang racket/base

;; 把 BIR 里的 raw i-asm 变成“已校验、已分配寄存器、已 native 化”的 asm block。
;;
;; 输入 raw i-asm: bind 是 (vreg mode key type)，instrs 是 vasm 表面指令。
;; 输出 i-asm:     bind 是 (preg mode slot type)，instrs 是 native 指令。

(provide elaborate-vasm)

(require racket/list
         racket/match
         "../bir/api.rkt"
         "model.rkt"
         "validate.rkt"
         "regalloc.rkt")

(define (errorf fmt . args) (apply error 'vasm-elaborate fmt args))

(define (elaborate-vasm m #:effects effect-fn #:native native-fn
                          #:normalize-preg [normalize values])
  (struct-copy bir-module m
               [codes (for/list ([c (in-list (bir-module-codes m))])
                        (elaborate-code c #:effects effect-fn #:native native-fn
                                        #:normalize-preg normalize))]))

(define (elaborate-code c #:effects effect-fn #:native native-fn #:normalize-preg normalize)
  (define layout (bir-code-layout c))
  (struct-copy bir-code c
               [blocks (for/list ([b (in-list (bir-code-blocks c))])
                         (elaborate-block b layout #:effects effect-fn #:native native-fn
                                          #:normalize-preg normalize))]))

(define (elaborate-block b layout #:effects effect-fn #:native native-fn #:normalize-preg normalize)
  (struct-copy bir-block b
               [instrs (for/list ([i (in-list (bir-block-instrs b))])
                         (elaborate-instr i layout #:effects effect-fn #:native native-fn
                                          #:normalize-preg normalize))]))

(define (elaborate-instr i layout #:effects effect-fn #:native native-fn #:normalize-preg normalize)
  (cond
    [(i-asm? i)
     (define vb (validate-asm-block (i-asm-bind i) (i-asm-effects i) (i-asm-instrs i)
                                    #:effects effect-fn
                                    #:normalize-preg normalize))
     (define colors (allocate-block vb #:normalize-preg normalize))
     (define bind* (for/list ([b (in-list (i-asm-bind i))])
                     (match-define (list v mode key type) b)
                     (define preg (hash-ref colors v (lambda () (errorf "unallocated vreg ~a" v))))
                     (define slot
                       (cond [(not key) #f]
                             [else (or (layout-slot layout key)
                                       (errorf "asm bind key has no slot: ~a" (key-name key)))]))
                     (list preg mode slot type)))
     (define instrs
       (append*
        (for/list ([ins (in-list (i-asm-instrs i))])
          (cond
            [(and (pair? ins) (eq? (car ins) 'fixed-reg)) '()]
            [else
             (define rewritten (rewrite-vregs ins colors))
             (define native (native-fn rewritten))
             (if native (list native) '())]))))
     (i-asm bind* (i-asm-effects i) instrs)]
    [else i]))

(define (rewrite-vregs x colors)
  (cond
    [(symbol? x) (hash-ref colors x x)]
    [(list? x) (map (lambda (e) (rewrite-vregs e colors)) x)]
    [else x]))
