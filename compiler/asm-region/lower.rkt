#lang racket/base

;; 把 BIR 里的 raw i-asm 变成“已校验、已分配寄存器、已 native 化”的 asm block。
;;
;; 有两条路径：
;;   - 统一分配（driver 使用）：asm-region/prepare 只校验；liveness/regalloc
;;     把 asm vreg 与 BIR 槽放进统一 machine 分配图；finish-asm-regions
;;     只消费 asm-colors/asm-plans 做 materialize。
;;   - 兼容门面：lower-asm-regions 只做 prepare + finish；不再包含旧的
;;     region liveness / region allocate。
;;
;; vreg 只在当前 asm 块内存在；跨块值必须走 rt 槽。

(provide lower-asm-regions
         finish-asm-regions
         i-asm->region)

(require racket/list
         "../common/api.rkt"
         "../core/api.rkt"
         "../regalloc/api.rkt"
         "region-model.rkt"
         "prepare.rkt")

(define (errorf fmt . args) (apply error 'asm-region-lower fmt args))

;; 统一分配（B 方案）后的收尾：颜色和 spill plan 都已由 regalloc 产出。
;; 这里只做 vreg -> preg 替换、plan -> native、边界 i-spill/i-reload。
(define (finish-asm-regions m prep #:native native-fn
                            #:spill-load [spill-load #f]
                            #:spill-store [spill-store #f]
                            #:normalize-preg [normalize values])
  (struct-copy bir-module m
               [codes (for/list ([c (in-list (bir-module-codes m))])
                        (finish-code c prep
                                     #:native native-fn
                                     #:spill-load spill-load
                                     #:spill-store spill-store))]))

(define (finish-code c prep #:native native-fn
                     #:spill-load spill-load #:spill-store spill-store)
  (define layout (bir-code-layout c))
  (define colors-table (bir-code-asm-colors c))
  (define plans-table (bir-code-asm-plans c))
  ;; instr-homes 以指令对象为 key；i-asm 会被替换成新的对象。
  (define old-homes (bir-code-instr-homes c))
  (define homes
    (and old-homes
         (let ([h (make-hasheq)])
           (for ([(k v) (in-hash old-homes)]) (hash-set! h k v))
           h)))
  (struct-copy bir-code c
               [instr-homes homes]
               [asm-colors #f]
               [asm-plans #f]
               [blocks
                (for/list ([b (in-list (bir-code-blocks c))])
                  (struct-copy bir-block b
                               [instrs
                                (append*
                                 (for/list ([i (in-list (bir-block-instrs b))])
                                   (if (and (i-asm? i) colors-table)
                                       (let-values ([(i* pre post)
                                                     (finish-instr c i layout prep
                                                                   colors-table plans-table
                                                                   #:native native-fn
                                                                   #:spill-load spill-load
                                                                   #:spill-store spill-store)])
                                         (when (and homes (i-asm? i*))
                                           (define h (hash-ref old-homes i #f))
                                           (when h (hash-set! homes i* h)))
                                         (append pre (list i*) post))
                                       (list i))))]))]))

(define (slot-sort slots)
  (sort (remove-duplicates slots)
        string<?
        #:key (lambda (s) (format "~a:~a" (slot-off s) (or (slot-name s) "")))))

(define (finish-instr c i layout prep colors-table plans-table
                      #:native native-fn #:spill-load spill-load
                      #:spill-store spill-store)
  (define cr (hash-ref (asm-preparation-checked prep) i))
  (define colors (hash-ref colors-table i
                           (lambda ()
                             (errorf "asm has no unified allocation: ~a" (i-asm-src i)))))
  ;; 只有拿到物理寄存器的 bind 才进入 i-asm-bind；spill 的 bind 由
  ;; spill plan / 边界 i-spill、i-reload 处理。
  (define bind*
    (for/list ([b (in-list (ar-checked-region-binds cr))]
               #:when (symbol? (hash-ref colors (ar-bind-name b) #f)))
      (define name (ar-bind-name b))
      (define preg (hash-ref colors name))
      (define source (ar-bind-source b))
      (define slot
        (cond [(not source) #f]
              [(slot? source) source]
              [else (or (layout-slot layout source)
                        (errorf "asm bind key has no slot: ~a" (key-name source)))]))
      (list preg (ar-bind-mode b) slot (ar-bind-type b))))
  ;; bind spill 使用源槽；若源槽在 asm 点仍有 register home，边界修正。
  (define written-names
    (for*/hash ([ins (in-list (ar-checked-region-instrs cr))]
                [x (in-list (ar-instr-writes ins))])
      (values x #t)))
  (define pre-slots '())
  (define post-slots '())
  (for ([b (in-list (ar-checked-region-binds cr))])
    (define name (ar-bind-name b))
    (define target (hash-ref colors name #f))
    (when (slot? target)
      (define source (ar-bind-source b))
      (when (and (slot? source) (bir-code-home-at c i source))
        (when (memq (ar-bind-mode b) '(in inout))
          (set! pre-slots (cons source pre-slots)))
        (when (or (memq (ar-bind-mode b) '(out inout))
                  (hash-has-key? written-names name))
          (set! post-slots (cons source post-slots))))))
  (define spill-src (derived-source (i-asm-src i)))
  (define pre (for/list ([s (in-list (slot-sort pre-slots))])
                (i-spill s spill-src)))
  (define post (for/list ([s (in-list (slot-sort post-slots))])
                 (i-reload s spill-src)))
  (define plan (and plans-table (hash-ref plans-table i #f)))
  (define instrs
    (cond
      [plan (materialize-plan plan native-fn spill-load spill-store)]
      [else (simple-asm-instrs cr colors native-fn)]))
  (values (i-asm bind* (i-asm-effects i) instrs (i-asm-src i))
          pre post))

(define (simple-asm-instrs cr colors native-fn)
  (define base-colors
    (for/hash ([(name c) (in-hash colors)] #:when (symbol? c))
      (values name c)))
  (append*
   (for/list ([ins (in-list (ar-checked-region-instrs cr))])
     (define src (ar-instr-src ins))
     (for/list ([native (in-list (native-fn
                                  (rewrite-vregs (ar-instr-datum ins) base-colors)))])
       (asm-instr native src)))))

(define (materialize-plan plan native-fn spill-load spill-store)
  (unless (and spill-load spill-store)
    (errorf "asm spill plan needs backend load/store callbacks"))
  (append*
   (for/list ([item (in-list plan)])
     (cond
       [(asm-plan-load? item)
        (for/list ([native (in-list (spill-load (asm-plan-load-scratch item)
                                                 (asm-plan-load-slot item)))])
          (asm-instr native (asm-plan-load-src item)))]
       [(asm-plan-store? item)
        (for/list ([native (in-list (spill-store (asm-plan-store-slot item)
                                                  (asm-plan-store-scratch item)))])
          (asm-instr native (asm-plan-store-src item)))]
       [(asm-plan-instr? item)
        (define ai (asm-plan-instr-ai item))
        (define src (ar-instr-src ai))
        (for/list ([native (in-list
                            (native-fn
                             (rewrite-vregs (ar-instr-datum ai)
                                            (asm-plan-instr-rewrite-map item))))])
          (asm-instr native src))]
       [else (errorf "bad asm plan item: ~a" item)]))))

(define (lower-asm-regions m #:effects effect-fn #:native native-fn
                          #:physical-register? physical-register?
                          #:spill-load [spill-load #f]
                          #:spill-store [spill-store #f]
                          #:normalize-preg [normalize values])
  ;; 兼容门面：统一分配必须已经写入 asm-colors；这里只 prepare checked
  ;; 并 materialize。没有 unified allocation 时由 finish 报错。
  (define prep (prepare-asm-regions m
                                    #:effects effect-fn
                                    #:physical-register? physical-register?
                                    #:normalize-preg normalize))
  (finish-asm-regions m prep #:native native-fn
                      #:spill-load spill-load
                      #:spill-store spill-store
                      #:normalize-preg normalize))

(define (rewrite-vregs x colors)
  (cond
    [(symbol? x) (hash-ref colors x x)]
    [(list? x) (map (lambda (e) (rewrite-vregs e colors)) x)]
    [else x]))
