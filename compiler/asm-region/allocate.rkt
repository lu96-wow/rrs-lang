#lang racket/base

;; 统一分配编排：BIR 槽 + asm vreg 进入同一张 machine 干涉图。
;;
;; 这是 asm-region 的上层职责；regalloc 只提供通用节点、干涉图、着色和
;; 槽 home/spill 原语。分配结束后一次性构造 allocated-code，
;; 不把 colors/plans 写回 BIR，也不产生半初始化的分配状态。

(provide allocate-registers)

(require racket/list
         racket/match
         racket/vector
         "../common/api.rkt"
         "../core/api.rkt"
         "../liveness/api.rkt"
         "../regalloc/api.rkt"
         "prepare.rkt"
         "events.rkt"
         "region-model.rkt"
         "asm-nodes.rkt"
         "result.rkt")

(define (asm-objects-of-code c)
  (for*/hash ([b (in-list (bir-code-blocks c))]
              [i (in-list (bir-block-instrs b))]
              #:when (i-asm? i))
    (values i #t)))

(define (asm-ids-of-code c prep)
  (define in-code (asm-objects-of-code c))
  (if (not prep)
      (hash)
      (let ([checked (asm-preparation-checked prep)])
        (for*/hash ([i (in-list (asm-preparation-order prep))]
                    #:when (hash-has-key? in-code i))
          (values (ar-checked-region-id (hash-ref checked i)) #t)))))

(define (allocate-registers m prep)
  (define checked (and prep (asm-preparation-checked prep)))
  (define asm-order (and prep (asm-preparation-order prep)))
  (define (extra-events i)
    (define cr (and checked (i-asm? i) (hash-ref checked i #f)))
    (and cr (asm-extra-events i cr)))
  (define (clobber-info i)
    (define cr (and checked (i-asm? i) (hash-ref checked i #f)))
    (cond
      [(not cr) (values #f #f)]
      [else
       (define clobbers (make-hash))
       (for ([ins (in-list (i-asm-instrs i))])
         (match (asm-instr-datum ins)
           [(list 'fixed-reg _v preg)
            (define p (canonical-preg preg))
            (when (memq p slot-registers)
              (hash-set! clobbers p #t))]
           [_ (void)]))
       (define exempt
         (for/hash ([b (in-list (i-asm-bind i))]
                    #:when (memq (cadr b) '(out inout)))
           (values (caddr b) #t)))
       (values clobbers exempt)]))
  (define (allocate-code c)
    (define layout (bir-code-layout c))
    (define addr-taken (address-taken-slots c))
    (define candidates (candidate-slots c layout addr-taken))
    (define asm-objs (asm-objects-of-code c))
    (define asm-ids (asm-ids-of-code c prep))
    (define has-asm? (positive? (hash-count asm-ids)))
    (cond
      [(and (zero? (hash-count candidates)) (not has-asm?))
       (allocated-code c
                       (slot-allocation (make-hash) (make-hash))
                       (asm-allocation (make-hash) (make-hash)))]
      [else
       (define mv (linearize-code c #:extra-events extra-events))
       (define lv (machine-liveness mv))
       (define intervals (live-intervals mv lv))
       (define live-in (mliveness-live-in lv))
       (define live-out (mliveness-live-out lv))
       (define positions (mfunc-positions mv))
       (define slot-nodes (collect-slot-nodes candidates intervals))
       (define all-asm-nodes
         (if has-asm?
             (build-asm-nodes prep intervals positions candidates)
             '()))
       (define asm-nodes
         (for/list ([n (in-list all-asm-nodes)]
                    #:when (hash-has-key? asm-ids
                                          (asm-vreg-asm-id (node-var n))))
           n))
       (define nodes (append slot-nodes asm-nodes))
       (define fixed (asm-fixed-map prep asm-nodes))
       (define coalesce (coalesce-map prep asm-nodes candidates fixed))
       (define forbidden (for/hash ([n (in-list nodes)])
                           (values n (node-forbidden n))))
       (define g (node-interference nodes))
       (define-values (colors spilled)
         (color-unified nodes g fixed forbidden))
       (define preferred (coalesce-preferred asm-nodes coalesce colors))
       (define regs (choose-slot-homes slot-nodes colors
                                       allocatable-registers
                                       #:preferred preferred))
       (define states (range-states slot-nodes colors regs))
       (define instr-homes (build-instr-homes mv slot-nodes states regs))
       (define-values (asm-colors0 layout*)
         (if has-asm?
             (choose-asm-colors asm-nodes colors prep c)
             (values (make-hash) layout)))
       (define asm-colors
         (if has-asm?
             (for/hash ([(i h) (in-hash asm-colors0)]
                        #:when (hash-has-key? asm-objs i))
               (values i h))
             (make-hash)))
       (define slot-alloc (slot-allocation regs instr-homes))
       (define asm-plans
         (if has-asm?
             (let ([pos-of (make-hasheq)])
               (for ([mi (in-vector positions)])
                 (define d (minstr-datum mi))
                 (when (ar-instr? d)
                   (hash-set! pos-of d (minstr-pos mi))))
               (build-asm-plans c slot-alloc layout* prep mv lv pos-of asm-colors))
             (make-hash)))
       (define c-base
         (struct-copy bir-code c
                      [layout layout*]
                      [blocks (insert-local-spills c mv regs states)]))
       (define c-final
         (struct-copy bir-code c-base
                      [blocks (insert-clobber-spills
                               c-base slot-alloc live-in live-out candidates
                               #:clobber-info clobber-info)]))
       (allocated-code c-final slot-alloc
                       (asm-allocation asm-colors asm-plans))]))
  (allocated-module (bir-module-path m)
                    (bir-module-globals m)
                    (for/list ([c (in-list (bir-module-codes m))])
                      (allocate-code c))))

;; 统一着色 + asm spill 迭代。
;; 槽节点不可 spill；未着色的 asm 节点按 spill cost 迭代移出。
(define (color-unified nodes g fixed forbidden)
  (define spillable (for/list ([n (in-list nodes)] #:when (node-spillable? n)) n))
  (let loop ([spilled (make-hash)])
    (define vertices
      (for/list ([n (in-list nodes)] #:unless (hash-has-key? spilled n)) n))
    (define colors
      (greedy-color g allocatable-registers
                    #:available-for node-candidates
                    #:fixed fixed
                    #:forbidden forbidden
                    #:vertices vertices
                    #:vertex-key node-key))
    (define uncolored
      (for/list ([n (in-list spillable)]
                 #:unless (or (hash-has-key? spilled n)
                              (hash-has-key? colors n)))
        n))
    (cond
      [(null? uncolored) (values colors spilled)]
      [else
       (define candidates (make-hash))
       (for ([u (in-list uncolored)])
         (hash-set! candidates u #t)
         (for ([n (in-hash-keys (graph-neighbors g u))])
           (when (and (node-spillable? n)
                      (not (hash-has-key? fixed n))
                      (hash-has-key? colors n))
             (hash-set! candidates n #t))))
       (for ([n (in-list (hash-keys fixed))]) (hash-remove! candidates n))
       (define victim (choose-spill-victim candidates))
       (hash-set! spilled victim #t)
       (loop spilled)])))
