#lang racket/base

;; BIR -> MIR 的指令选择。
;;
;; 当前阶段：
;;   - 标量/地址/load/store/branch 已按 native 形状展开；
;;   - i-call / i-tailcall / 聚合 return 先保留为 MIR macro，后续 expand-abi
;;     再展开成显式建帧/参数复制序列；
;;   - i-asm 降成 mir-asm macro，但 bind/fixed/raw 已经映射到 MIR vreg。
;;
;; 这一阶段不改变现有 pipeline，只产出可校验的 MIR0。

(provide select-module
         select-bir-module
         select-code)

(require racket/list
         racket/match
         "../common/api.rkt"
         "../types/api.rkt"
         "../core/api.rkt"
         "../asm-region/prepare.rkt"
         "../asm-region/region-model.rkt"
         "mir.rkt")

(define (errorf fmt . args) (apply error 'mir-select fmt args))

;; ---------------------------------------------------------------------------
;; 小工具

(define (slot-order-key s)
  (format "~a:~a" (slot-off s) (or (slot-name s) "")))

(define (slot-name-is? s name)
  (equal? (slot-name s) name))

(define (candidate-slot? s addr-taken)
  (define t (slot-type s))
  (and (eq? (slot-region s) 'raw)
       (not (hash-has-key? addr-taken s))
       (not (slot-name-is? s "sret"))
       (or (int-type? t)
           (type-ptr? t)
           (type-lambda-ptr? t)
           (type-bool? t))))

(define (address-taken-slots c)
  (define h (make-hash))
  (for* ([b (in-list (bir-code-blocks c))]
         [i (in-list (bir-block-instrs b))])
    (match i
      [(? i-addrof?)
       (define s (i-addrof-slot i))
       (when (slot? s) (hash-set! h s #t))]
      [_ (void)]))
  h)

(define (global-type-of label by-global)
  (or (hash-ref by-global label #f)
      (errorf "unknown global type for ~a" label)))

(define (canonical-preg* p) (canonical-preg p))

;; ---------------------------------------------------------------------------
;; 一个 code

(define (select-code c #:by-global [by-global (hash)]
                     #:asm-prep [prep #f]
                     #:asm-checked [checked #f])
  (define layout (bir-code-layout c))
  (define addr-taken (address-taken-slots c))
  (define candidates (make-hash))
  (for ([s (in-list (frame-layout-slots layout))])
    (when (candidate-slot? s addr-taken)
      (hash-set! candidates s #t)))

  ;; 每个 candidate slot 一个 value vreg。顺序确定。
  (define slot->vreg (make-hash))
  (define next-id (box 0))
  (define (fresh-id!)
    (define n (unbox next-id))
    (set-box! next-id (add1 n))
    n)
  (for ([s (in-list (sort (hash-keys candidates) string<? #:key slot-order-key))])
    (define id (fresh-id!))
    (define v (mir-vreg id 'value 'gpr (slot-type s) (m-frame s) #f #t
                        (slot-key s) (slot-temp? s)
                        (format "v:~a:~a" (slot-off s) (or (slot-name s) ""))))
    (hash-set! slot->vreg s v))

  (define (vreg-of s) (hash-ref slot->vreg s #f))
  (define (candidate? s) (and (slot? s) (hash-has-key? candidates s)))

  ;; 输出按块收集。
  (define (out-rev->list rev) (reverse rev))

  ;; 选区：src 是整数或 slot。
  (define (value-operand! out s origin)
    (cond
      [(exact-integer? s) (values out (m-imm s))]
      [(slot? s)
       (define v (vreg-of s))
       (cond
         [v (values out (m-vreg v))]
         [else
          (define t (fresh-temp!))
          (define i (mir-instr 'load
                               (list (m-type (slot-type s)) (m-vreg t) (m-frame s) (m-imm 0))
                               (i-src origin) origin))
          (values (cons i out) (m-vreg t))])]
      [else (errorf "bad value operand: ~a" s)]))

  (define (temp-vreg!)
    (define id (fresh-id!))
    (mir-vreg id 'scratch 'gpr #f #f #f #f #f #t (format "s:~a" id)))

  (define (fresh-temp!) (temp-vreg!))

  ;; 目标：candidate -> vreg；frame -> temp + store。
  (define (emit-to-dst! out dst f origin)
    ;; f : (lambda (out dst-operand) (values out' ...))
    (cond
      [(not dst) (f out #f)]
      [(candidate? dst)
       (f out (m-vreg (vreg-of dst)))]
      [else
       (define t (fresh-temp!))
       (define-values (out* _) (f out (m-vreg t)))
       (define st (mir-instr 'store
                             (list (m-type (slot-type dst)) (m-frame dst) (m-imm 0) (m-vreg t))
                             (i-src origin) origin))
       (values (cons st out*) #f)]))

  (define (addr-operand! out s origin)
    ;; s 是地址槽或整数地址？BIR 的 addr 都是 slot。
    (value-operand! out s origin))

  (define (off-operand! out off origin)
    (cond
      [(exact-integer? off) (values out (m-imm off))]
      [(slot? off) (value-operand! out off origin)]
      [else (errorf "bad offset operand: ~a" off)]))

  (define checked* checked)

  ;; asm 选择：把 checked region 降成 mir-asm macro。
  ;; 返回 (values out-rev name->vreg)。
  (define (select-asm! out i)
    (define cr (and checked* (hash-ref checked* i #f)))
    (unless cr
      (errorf "asm instruction has no checked region: ~a" (i-asm-src i)))
    (define bind-map (make-hash))
    ;; 1. 创建 bind vreg；fixed 单独处理。
    (for ([b (in-list (ar-checked-region-binds cr))])
      (define name (ar-bind-name b))
      (define source (ar-bind-source b))
      (define fixed (for/first ([f (in-list (ar-checked-region-fixed cr))]
                                #:when (eq? (ar-fixed-name f) name))
                      f))
      (define v
        (cond
          [fixed
           (define id (fresh-id!))
           (mir-vreg id 'fixed 'gpr (ar-bind-type b) #f
                     (canonical-preg* (ar-fixed-preg fixed)) #f
                     #f #t
                     (format "a:~a" name))]
          [else
           (define id (fresh-id!))
           (define backup
             (if (slot? source)
                 (m-frame source)
                 (m-fresh id)))
           (mir-vreg id 'asm 'gpr (ar-bind-type b) backup #f #t
                     #f #t
                     (format "a:~a" name))]))
      (hash-set! bind-map name v))
    (define name->vreg
      (for/fold ([h (make-hash)]) ([b (in-list (ar-checked-region-binds cr))])
        (hash-set! h (ar-bind-name b) (hash-ref bind-map (ar-bind-name b)))
        h))
    (define name->vreg-op
      (for/hash ([(name v) (in-hash name->vreg)])
        (values name (m-vreg v))))
    (define (names->vregs names)
      (remove-duplicates
       (for*/list ([x (in-list names)]
                   [v (in-value (hash-ref name->vreg x #f))]
                   #:when v)
         (m-vreg v))))
    (define fixed-defs
      (remove-duplicates
       (for/list ([f (in-list (ar-checked-region-fixed cr))])
         (m-vreg (hash-ref name->vreg (ar-fixed-name f))))))
    (define end-live
      (remove-duplicates
       (for/list ([name (in-list (ar-checked-region-end-live cr))]
                  #:when (hash-has-key? name->vreg name))
         (m-vreg (hash-ref name->vreg name)))))
    (define asm-src (i-asm-src i))
    ;; 2. 边界 move + 逐条 raw 指令。
    (define region-instrs
      (append
       ;; in / inout 之前
       (append*
        (for/list ([b (in-list (ar-checked-region-binds cr))])
          (define name (ar-bind-name b))
          (define mode (ar-bind-mode b))
          (define source (ar-bind-source b))
          (define v (hash-ref bind-map name))
          (if (and (slot? source) (memq mode '(in inout)))
              (list
               (cond
                 [(candidate? source)
                  (mir-instr 'mov (list (m-vreg v) (m-vreg (vreg-of source)))
                             (derived-source asm-src) i)]
                 [else
                  (mir-instr 'load
                             (list (m-type (slot-type source)) (m-vreg v)
                                   (m-frame source) (m-imm 0))
                             (derived-source asm-src) i)]))
              '())))
       ;; asm-start：fixed vreg 在 region 入口定义，使 live range 覆盖整个 region。
       (list (mir-instr 'asm-start (list fixed-defs) asm-src i))
       ;; 每条 raw 指令一个 MIR op；liveness 按指令而不是整个 region。
       (for/list ([ins (in-list (ar-checked-region-instrs cr))])
         (define uses (names->vregs (ar-instr-reads ins)))
         (define defs (names->vregs (ar-instr-writes ins)))
         (define clobbers
           (remove-duplicates
            (for/list ([x (in-list (ar-instr-writes ins))]
                       #:unless (hash-has-key? name->vreg x))
              (if (symbol? x) (canonical-preg* x) x))))
         (mir-instr 'asm
                    (list (list (asm-instr (ar-instr-datum ins) (ar-instr-src ins)))
                          name->vreg-op uses defs clobbers)
                    (ar-instr-src ins) i))
       ;; asm-end：out/inout/fixed 活到 region 末尾。
       (list (mir-instr 'asm-end (list end-live) asm-src i))
       ;; out / inout 之后
       (append*
        (for/list ([b (in-list (ar-checked-region-binds cr))])
          (define name (ar-bind-name b))
          (define mode (ar-bind-mode b))
          (define source (ar-bind-source b))
          (define v (hash-ref bind-map name))
          (if (and (slot? source) (memq mode '(out inout)))
              (list
               (cond
                 [(candidate? source)
                  (mir-instr 'mov (list (m-vreg (vreg-of source)) (m-vreg v))
                             (derived-source asm-src) i)]
                 [else
                  (mir-instr 'store
                             (list (m-type (slot-type source)) (m-frame source)
                                   (m-imm 0) (m-vreg v))
                             (derived-source asm-src) i)]))
              '())))))
    ;; out 是 reverse 累积，把 forward 的 region-instrs 压进去。
    (append (reverse region-instrs) out))

  ;; 一条非 term 指令。
  (define (select-instr! out i)
    (define src (i-src i))
    (cond
      [(i-const? i)
       (define op (i-const-op i))
       (define src-op
         (cond
           [(exact-integer? op) (m-imm op)]
           [(m-sym? op) op]
           [(and (pair? op) (eq? (car op) 'layout)) (m-sym op)]
           [(and (pair? op) (eq? (car op) 'entry)) (m-sym (cdr op))]
           [(and (pair? op) (eq? (car op) 'image)) (m-sym op)]
           [(pair? op) (m-sym (cdr op))] ; (label . chain) / (lambda-desc . chain)
           [else (m-sym op)]))
       (define-values (out* _)
         (emit-to-dst! out (i-const-dst i)
                       (lambda (o d)
                         (values (cons (mir-instr 'li (list d src-op) src i) o) #f))
                       i))
       out*]
      [(i-mov? i)
       (define-values (out1 v) (value-operand! out (i-mov-src i) i))
       (define-values (out2 _)
         (emit-to-dst! out1 (i-mov-dst i)
                       (lambda (o d) (values (cons (mir-instr 'mov (list d v) src i) o) #f))
                       i))
       out2]
      [(i-binop? i)
       (define op (i-binop-op i))
       (define-values (out1 a) (value-operand! out (i-binop-a i) i))
       (define-values (out2 b) (value-operand! out1 (i-binop-b i) i))
       (define-values (out3 _)
         (emit-to-dst! out2 (i-binop-dst i)
                       (lambda (o d) (values (cons (mir-instr 'binop (list op d a b) src i) o) #f))
                       i))
       out3]
      [(i-cmp? i)
       (define cc (i-cmp-cc i))
       (define-values (out1 a) (value-operand! out (i-cmp-a i) i))
       (define-values (out2 b) (value-operand! out1 (i-cmp-b i) i))
       (define-values (out3 _)
         (emit-to-dst! out2 (i-cmp-dst i)
                       (lambda (o d) (values (cons (mir-instr 'cmp (list cc d a b) src i) o) #f))
                       i))
       out3]
      [(i-norm? i)
       (define t (i-norm-type i))
       (define-values (out1 v) (value-operand! out (i-norm-src i) i))
       (define-values (out2 _)
         (emit-to-dst! out1 (i-norm-dst i)
                       (lambda (o d)
                         (values (cons (mir-instr 'norm (list d v (m-type t)) src i) o) #f))
                       i))
       out2]
      [(i-load? i)
       (define t (i-load-type i))
       (define-values (out1 base) (value-operand! out (i-load-addr i) i))
       (define-values (out2 off) (off-operand! out1 (i-load-off i) i))
       (define-values (out3 _)
         (emit-to-dst! out2 (i-load-dst i)
                       (lambda (o d)
                         (values (cons (mir-instr 'load (list (m-type t) d base off) src i) o) #f))
                       i))
       out3]
      [(i-store? i)
       (define t (i-store-type i))
       (define-values (out1 base) (value-operand! out (i-store-addr i) i))
       (define-values (out2 off) (off-operand! out1 (i-store-off i) i))
       (define-values (out3 v) (value-operand! out2 (i-store-src i) i))
       (cons (mir-instr 'store (list (m-type t) base off v) src i) out3)]
      [(i-addrof? i)
       (define-values (out* _)
         (emit-to-dst! out (i-addrof-dst i)
                       (lambda (o d)
                         (values (cons (mir-instr 'lea-frame (list d (m-frame (i-addrof-slot i))) src i) o) #f))
                       i))
       out*]
      [(i-addr? i)
       (define-values (out1 base) (value-operand! out (i-addr-base i) i))
       (define-values (out2 off) (off-operand! out1 (i-addr-off i) i))
       (define-values (out3 _)
         (emit-to-dst! out2 (i-addr-dst i)
                       (lambda (o d)
                         (values (cons (mir-instr 'lea (list d base off) src i) o) #f))
                       i))
       out3]
      [(i-copy-at? i)
       (define-values (out1 dst) (value-operand! out (i-copy-at-dst i) i))
       (define-values (out2 srcv) (value-operand! out1 (i-copy-at-src i) i))
       (cons (mir-instr 'copy-bytes (list dst srcv (m-imm (i-copy-at-size i))) src i) out2)]
      [(i-zero? i)
       (define s (i-zero-dst i))
       (define tmp (fresh-temp!))
       (define out1 (cons (mir-instr 'lea-frame (list (m-vreg tmp) (m-frame s)) src i) out))
       (cons (mir-instr 'zero-bytes (list (m-vreg tmp) (m-imm (type-size (i-zero-type i)))) src i)
             out1)]
      [(i-global-get? i)
       (errorf "internal: global-get reached select-instr!")]
      [(i-global-set? i)
       (errorf "internal: global-set reached select-instr!")]
      [(i-label? i)
       (cons (mir-instr 'label (list (m-label (i-label-id i))) src i) out)]
      [(i-call? i)
       (define dst (i-call-dst i))
       (define dst-op (cond [(not dst) #f]
                            [(candidate? dst) (m-vreg (vreg-of dst))]
                            [else (m-frame dst)]))
       (define dst-type (and dst (m-type (slot-type dst))))
       (define rand-ops
         (for/list ([r (in-list (i-call-rands i))])
           (cond [(candidate? r) (m-vreg (vreg-of r))]
                 [else (m-frame r)])))
       (define ret-id (i-call-ret-id i))
       (define c1 (cons (mir-instr 'call
                                   (list dst-op dst-type (m-sym (i-call-sym i))
                                         rand-ops (m-label ret-id))
                                   src i)
                        out))
       (cons (mir-instr 'label (list (m-label ret-id)) src i) c1)]
      [(i-asm? i) (select-asm! out i)]
      [else (errorf "cannot select BIR instruction: ~a" i)]))

  ;; term。返回 (values pre-instrs-rev term)；brz/brnz 的操作数可能需要
  ;; 从帧槽 load 到一个 temp，因此 term 前允许有指令。
  (define (select-term! t)
    (define src (i-src t))
    (cond
      [(not t) (values '() #f)]
      [(i-jump? t)
       (values '() (mir-instr 'jump (list (m-label (i-jump-id t))) src t))]
      [(i-brz? t)
       (define-values (out v) (value-operand! '() (i-brz-a t) t))
       (values out (mir-instr 'brz (list v (m-label (i-brz-id t))) src t))]
      [(i-brnz? t)
       (define-values (out v) (value-operand! '() (i-brnz-a t) t))
       (values out (mir-instr 'brnz (list v (m-label (i-brnz-id t))) src t))]
      [(i-ret? t)
       (define v (i-ret-value t))
       (values '() (if v
                       (mir-instr 'ret (list (if (candidate? v) (m-vreg (vreg-of v)) (m-frame v))
                                             (m-type (slot-type v)))
                                  src t)
                       (mir-instr 'ret (list #f #f) src t)))]
      [(i-tailcall? t)
       (define rand-ops
         (for/list ([r (in-list (i-tailcall-rands t))])
           (cond [(candidate? r) (m-vreg (vreg-of r))]
                 [else (m-frame r)])))
       (values '() (mir-instr 'tailcall
                              (list (m-sym (i-tailcall-sym t)) rand-ops (m-label (i-tailcall-ret-id t)))
                              src t))]
      [else (errorf "cannot select BIR term: ~a" t)]))

  ;; 全局 get/set 需要 by-global；上面 placeholder 分支换成这里实现。
  (define (select-global-get out i)
    (define label (i-global-get-label i))
    (define t (global-type-of label by-global))
    (define tmp (fresh-temp!))
    (define out1 (cons (mir-instr 'li (list (m-vreg tmp) (m-sym label)) (i-src i) i) out))
    (define-values (out2 _)
      (emit-to-dst! out1 (i-global-get-dst i)
                    (lambda (o d)
                      (values (cons (mir-instr 'load (list (m-type t) d (m-vreg tmp) (m-imm 0))
                                               (i-src i) i)
                                    o)
                              #f))
                    i))
    out2)
  (define (select-global-set out i)
    (define label (i-global-set-label i))
    (define t (global-type-of label by-global))
    (define tmp (fresh-temp!))
    (define out1 (cons (mir-instr 'li (list (m-vreg tmp) (m-sym label)) (i-src i) i) out))
    (define-values (out2 v) (value-operand! out1 (i-global-set-src i) i))
    (cons (mir-instr 'store (list (m-type t) (m-vreg tmp) (m-imm 0) v) (i-src i) i) out2))

  ;; 替换 select-instr! 中对 global 的 placeholder：在外层 block 循环里先处理。
  (define (select-instr* out i)
    (cond
      [(i-global-get? i) (select-global-get out i)]
      [(i-global-set? i) (select-global-set out i)]
      [else (select-instr! out i)]))

  (define blocks
    (for/list ([b (in-list (bir-code-blocks c))])
      (define rev
        (for/fold ([out '()]) ([i (in-list (bir-block-instrs b))])
          (select-instr* out i)))
      (define-values (pre term) (select-term! (bir-block-term b)))
      (mir-block (bir-block-label b)
                 (out-rev->list (append pre rev))
                 term
                 (bir-block-src b))))

  (mir-code (bir-code-label c)
            (bir-code-sym c)
            (for/list ([s (in-list (bir-code-params c))])
              (mir-param s (slot-name s) (slot-type s)))
            (bir-code-ret c)
            layout
            (bir-code-entry c)
            blocks
            (bir-code-src c)))

(define (select-bir-module m #:asm-prep [prep #f])
  (select-module m #:asm-prep prep))

(define (select-module m #:asm-prep [prep #f])
  (define checked (and prep (asm-preparation-checked prep)))
  (define by-global
    (for/hash ([g (in-list (bir-module-globals m))])
      (values (bir-global-label g) (bir-global-type g))))
  (mir-module (bir-module-path m)
              (bir-module-globals m)
              (for/list ([c (in-list (bir-module-codes m))])
                (select-code c #:by-global by-global
                             #:asm-prep prep
                             #:asm-checked checked))))
