#lang racket/base

;; 把 BIR 里的 raw i-asm 变成“已校验、已分配寄存器、已 native 化”的 asm block。
;;
;; 现在每个 i-asm 是一个独立的 asm-region：
;;   - vreg 只在当前 asm 块内存在；
;;   - fixed-reg 只约束当前块；
;;   - 不同 asm 块不共享 vreg/temp/fixed，也不共享颜色保留；
;;   - 跨块值必须走 rt 槽。
;;
;; 旧 vasm 的跨 asm temp / s2-s6 路径已删除。

(provide lower-asm-regions
         i-asm->region)

(require racket/list
         racket/match
         "../common/api.rkt"
         "../core/api.rkt"
         "../regalloc/api.rkt"
         "region-model.rkt"
         "elaborate.rkt")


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

(define (errorf fmt . args) (apply error 'asm-region-lower fmt args))

(define (lower-asm-regions m #:effects effect-fn #:native native-fn
                          #:physical-register? physical-register?
                          #:normalize-preg [normalize values])
  (struct-copy bir-module m
               [codes (for/list ([c (in-list (bir-module-codes m))])
                        (elaborate-code c #:effects effect-fn #:native native-fn
                                        #:physical-register? physical-register?
                                        #:normalize-preg normalize))]))

(define (elaborate-code c #:effects effect-fn #:native native-fn
                          #:physical-register? physical-register?
                          #:normalize-preg normalize)
  (define c* (coalesce-asm-regs c #:normalize-preg normalize))
  (define layout (bir-code-layout c*))
  ;; instr-homes 以指令对象为 key；i-asm 会被替换成新的对象，
  ;; 这里把 home 表复制并同步到新 i-asm 上。
  (define old-homes (bir-code-instr-homes c*))
  (define homes
    (and old-homes
         (let ([h (make-hasheq)])
           (for ([(k v) (in-hash old-homes)]) (hash-set! h k v))
           h)))
  (struct-copy bir-code c*
               [instr-homes homes]
               [blocks
                (for/list ([b (in-list (bir-code-blocks c*))])
                  (struct-copy bir-block b
                               [instrs
                                (for/list ([i (in-list (bir-block-instrs b))]
                                           [idx (in-naturals)])
                                  (define i*
                                    (elaborate-instr i layout
                                                     #:region-id (list (bir-block-label b) idx)
                                                     #:effects effect-fn
                                                     #:native native-fn
                                                     #:physical-register? physical-register?
                                                     #:normalize-preg normalize))
                                  (when (and homes (i-asm? i) (i-asm? i*))
                                    (define h (hash-ref old-homes i #f))
                                    (when h (hash-set! homes i* h)))
                                  i*)]))]))

;; ---------------------------------------------------------------------------
;; coalesce：out/inout 的 BIR home 变成 region 级 fixed

(define (coalesce-asm-regs c #:normalize-preg normalize)
  (define slot-regs (bir-code-regs c))
  (cond
    [(not slot-regs) c]
    [else
     ;; coalesce 会替换 i-asm 对象；同步复制 instr-homes。
     (define old-homes (bir-code-instr-homes c))
     (define homes
       (and old-homes
            (let ([h (make-hasheq)])
              (for ([(k v) (in-hash old-homes)]) (hash-set! h k v))
              h)))
     (struct-copy bir-code c
                  [instr-homes homes]
                  [blocks
                   (for/list ([b (in-list (bir-code-blocks c))])
                     (struct-copy bir-block b
                                  [instrs
                                   (for/list ([i (in-list (bir-block-instrs b))])
                                     (define i* (coalesce-instr c i normalize))
                                     (when (and homes (i-asm? i) (i-asm? i*))
                                       (define h (hash-ref old-homes i #f))
                                       (when h (hash-set! homes i* h)))
                                     i*)]))])]))

(define (fixed-reg-names instrs)
  (for/fold ([h (make-hash)]) ([ins (in-list instrs)])
    (match (asm-instr-datum ins)
      [(list 'fixed-reg v _preg) (hash-set! h v #t) h]
      [_ h])))

(define (coalesce-instr c i normalize)
  (cond
    [(not (i-asm? i)) i]
    [else
     (define instrs (i-asm-instrs i))
     (define existing (fixed-reg-names instrs))
     (define used-pregs
       (for/fold ([h (make-hash)]) ([ins (in-list instrs)])
         (match (asm-instr-datum ins)
           [(list 'fixed-reg _v preg) (hash-set! h (normalize preg) #t) h]
           [_ h])))
     (define adds
       (for/list ([bind (in-list (i-asm-bind i))])
         (match-define (list v mode source _type) bind)
         ;; 只有该 asm 指令处 home 仍生效时才 coalesce；局部 spill 的
         ;; memory interval 必须保留边界 load/store。
         (define preg (and (memq mode '(out inout))
                           (slot? source)
                           (bir-code-home-at c i source)))
         (and preg
              (not (hash-has-key? existing v))
              (not (hash-has-key? used-pregs preg))
              (begin (hash-set! used-pregs preg #t)
                     (asm-instr (list 'fixed-reg v preg)
                                (derived-source (i-asm-src i)))))))
     (define adds* (filter values adds))
     (if (null? adds*)
         i
         (struct-copy i-asm i [instrs (append adds* instrs)]))]))

;; ---------------------------------------------------------------------------
;; 一个 i-asm = 一个独立 region

(define (elaborate-instr i layout
                         #:region-id region-id
                         #:effects effect-fn
                         #:native native-fn
                         #:physical-register? physical-register?
                         #:normalize-preg normalize)
  (cond
    [(not (i-asm? i)) i]
    [else
     (define region (i-asm->region region-id i))
     (define allocation
       (elaborate-region region
                         #:effects effect-fn
                         #:physical-register? physical-register?
                         #:normalize-preg normalize))
     (define colors (ar-allocation-colors allocation))
     (define bind*
       (for/list ([b (in-list (ar-allocation-binds allocation))])
         (define name (ar-bind-name b))
         (define preg (hash-ref colors name
                                (lambda () (errorf "unallocated vreg ~a" name))))
         (define source (ar-bind-source b))
         (define slot
           (cond [(not source) #f]
                 [(slot? source) source]
                 [else (or (layout-slot layout source)
                           (errorf "asm bind key has no slot: ~a" (key-name source)))]))
         (list preg (ar-bind-mode b) slot (ar-bind-type b))))
     (define instrs
       (append*
        (for/list ([ins (in-list (ar-allocation-instrs allocation))])
          (define src (ar-instr-src ins))
          (for/list ([native (in-list (native-fn (rewrite-vregs (ar-instr-datum ins) colors)))])
            (asm-instr native src)))))
     (i-asm bind* (i-asm-effects i) instrs (i-asm-src i))]))

(define (rewrite-vregs x colors)
  (cond
    [(symbol? x) (hash-ref colors x x)]
    [(list? x) (map (lambda (e) (rewrite-vregs e colors)) x)]
    [else x]))
