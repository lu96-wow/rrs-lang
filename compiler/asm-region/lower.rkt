#lang racket/base

;; 把 allocated-code 里的 raw i-asm 变成“已校验、已分配寄存器、已 native 化”
;; 的 asm block，并产出 machine-module。
;;
;; 颜色和 spill plan 都已由 allocate.rkt 产出；这里只做 vreg -> preg、
;; plan -> native、边界 i-spill/i-reload，以及 i-asm 对象替换后的
;; instr-homes key 同步。

(provide lower-asm-regions)

(require racket/list
         "../common/api.rkt"
         "../core/api.rkt"
         "region-model.rkt"
         "prepare.rkt"
         "spill-plan.rkt"
         "result.rkt")

(define (errorf fmt . args) (apply error 'asm-region-lower fmt args))

(define (lower-asm-regions allocated prep #:native native-fn
                           #:spill-load [spill-load #f]
                           #:spill-store [spill-store #f]
                           #:normalize-preg [normalize-preg values])
  (machine-module (allocated-module-path allocated)
                  (allocated-module-globals allocated)
                  (for/list ([ac (in-list (allocated-module-codes allocated))])
                    (lower-code ac prep
                                #:native native-fn
                                #:spill-load spill-load
                                #:spill-store spill-store
                                #:normalize-preg normalize-preg))))

(define (lower-code ac prep #:native native-fn
                    #:spill-load spill-load #:spill-store spill-store
                    #:normalize-preg normalize-preg)
  (define c (allocated-code-code ac))
  (define layout (bir-code-layout c))
  (define slot-alloc (allocated-code-slot-alloc ac))
  (define asm-alloc (allocated-code-asm-alloc ac))
  (define colors-table (asm-allocation-colors asm-alloc))
  (define plans-table (asm-allocation-plans asm-alloc))
  (define old-homes (slot-allocation-instr-homes slot-alloc))
  (define homes (make-hasheq))
  (for ([(k v) (in-hash old-homes)]) (hash-set! homes k v))
  (define blocks
    (for/list ([b (in-list (bir-code-blocks c))])
      (struct-copy bir-block b
                   [instrs
                    (append*
                     (for/list ([i (in-list (bir-block-instrs b))])
                       (if (i-asm? i)
                           (let-values ([(i* pre post)
                                         (finish-instr c slot-alloc i layout prep
                                                       colors-table plans-table
                                                       #:native native-fn
                                                       #:spill-load spill-load
                                                       #:spill-store spill-store
                                                       #:normalize-preg normalize-preg)])
                             (when (i-asm? i*)
                               (hash-remove! homes i)
                               (define h (hash-ref old-homes i #f))
                               (when h (hash-set! homes i* h)))
                             (append pre (list i*) post))
                           (list i))))])))
  (machine-code (struct-copy bir-code c [blocks blocks])
                (slot-allocation (slot-allocation-regs slot-alloc) homes)))

(define (slot-sort slots)
  (sort (remove-duplicates slots)
        string<?
        #:key (lambda (s) (format "~a:~a" (slot-off s) (or (slot-name s) "")))))

(define (finish-instr c slot-alloc i layout prep colors-table plans-table
                      #:native native-fn #:spill-load spill-load
                      #:spill-store spill-store #:normalize-preg normalize-preg)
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
      (when (and (slot? source) (slot-home-at slot-alloc i source))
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

(define (rewrite-vregs x map)
  (cond
    [(symbol? x) (hash-ref map x x)]
    [(pair? x) (cons (rewrite-vregs (car x) map)
                     (rewrite-vregs (cdr x) map))]
    [(vector? x) (for/vector ([y (in-vector x)]) (rewrite-vregs y map))]
    [else x]))

(define (materialize-plan plan native-fn spill-load spill-store)
  (unless (and spill-load spill-store)
    (errorf "asm spill plan requires spill-load/spill-store"))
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
        (for/list ([native (in-list (native-fn
                                     (rewrite-vregs (ar-instr-datum ai)
                                                    (asm-plan-instr-rewrite-map item))))])
          (asm-instr native (ar-instr-src ai)))]
       [else (errorf "bad asm plan item: ~a" item)]))))
