#lang racket/base
(require rackunit racket/list racket/match racket/string
         "../frontend/api.rkt"
         "../typecheck/api.rkt"
         "../liveness/api.rkt"
         "../regalloc/api.rkt"
         "../asm-region/api.rkt"
         "../layout/api.rkt"
         "../backend/api.rkt"
         "../lang/rt/api.rkt"
         "../lang/asm/api.rkt"
         "../types/api.rkt"
         "../common/api.rkt"
         "../driver/api.rkt"
         "../core/api.rkt")

;; B 方案：asm vreg 与 BIR 槽进入同一个 machine 分配图。
;;
;; 场景：把 asm-region 的所有非 fixed 候选寄存器都用 fixed-reg 占满，
;; 再放一个普通 temp。统一分配器应当从 slot-home 寄存器里取一个颜色，
;; 而不是报 “no register”。

;; asm vreg colors are keyed by hygienic names.  Display prefixes keep the
;; tests independent of the generated unique suffix.
(define (color-for colors spelling)
  (define prefix (format "~a." spelling))
  (for/first ([(name color) (in-hash colors)]
              #:when (string-prefix? (symbol->string name) prefix))
    color))

(define fixed-binds
  (map (lambda (r) (string->symbol (format "f~a" (symbol->string r))))
       asm-region-registers))

(define bind-src
  (string-join
   (append
    (map (lambda (v) (format "(temp ~a (s64))" v)) fixed-binds)
    (list "(temp u (s64))"))
   " "))

(define fixed-src
  (string-join
   (map (lambda (v r) (format "(fixed-reg ~a ~a)" v r))
        fixed-binds asm-region-registers)
   " "))

(define src
  (format "(module m rt
     (define-fun main () void
       (asm (bind (~a))
            (effects)
            ~a
            (li u 1))
       (return))
     (provide main))"
          bind-src fixed-src))

(define pa (analyze-program (expand-rt-program (read-syntax-string src))))
(define checked (hash-ref (program-analysis-checked pa) 'm))
(define bir0 (verify-module (lower-module checked)))

(define prep
  (prepare-asm-regions bir0
                       #:effects vasm-instr-effects
                       #:physical-register? vasm-physical-register?
                       #:normalize-preg normalize-physical-register))

;; machine view 确实展开了 asm 内部指令。
(define c0 (car (bir-module-codes bir0)))
(define checked0 (asm-preparation-checked prep))
(define m (linearize-code c0
                          #:extra-events
                          (lambda (i)
                            (define cr (and (i-asm? i) (hash-ref checked0 i #f)))
                            (and cr (asm-extra-events i cr)))))
(check-true
 (for/or ([mi (in-vector (mfunc-positions m))])
   (eq? (minstr-kind mi) 'asm-sub)))

(define allocated (allocate-registers bir0 prep))
(define ac (car (allocated-module-codes allocated)))
(define c (allocated-code-code ac))
(define asm-i
  (for*/first ([b (in-list (bir-code-blocks c))]
               [i (in-list (bir-block-instrs b))]
               #:when (i-asm? i))
    i))
(check-true (i-asm? asm-i))
(define colors (hash-ref (asm-allocation-colors (allocated-code-asm-alloc ac)) asm-i))
(define u-color (color-for colors 'u))
(check-true (and (memq u-color slot-home-registers) #t))

;; 显式 fixed 的颜色保持不变。
(for ([v (in-list fixed-binds)] [p (in-list asm-region-registers)])
  (check-equal? (color-for colors (symbol->string v)) p))

(printf "asm-unified-test: ok\n")

;; coalescing：out/inout 绑定的 vreg 与槽 home 同色，边界 move 可省略。
(define coal-src #<<SRC
(module rt rt
  (provide underflow)
  (define-fun underflow () void (return)))
(module m rt
  (require rt)
  (bind-rt-entry main)
  (define-fun main () void
    (let (((s64 y) 65))
      (asm (bind ((inout y a) (temp t (s64))))
           (effects)
           (li t 1)
           (add a a t))
      (return)))
  (provide main))
(module l layout
  (region text (base #x80000000) (size #x1000) (align 4096) (flags r x))
  (region rodata (base #x80001000) (size #x1000) (align 4096) (flags r))
  (region data (base #x80002000) (size #x10000) (align 4096) (flags r w))
  (region bss (base #x80012000) (size #x1000) (align 4096) (flags r w))
  (entry (m main)))
SRC
)

(define coal-pa
  (analyze-program (expand-rt-program (read-syntax-string coal-src))))
(define coal-checked (hash-ref (program-analysis-checked coal-pa) 'm))
(define coal-bir0 (verify-module (lower-module coal-checked)))
(define coal-prep
  (prepare-asm-regions coal-bir0
                       #:effects vasm-instr-effects
                       #:physical-register? vasm-physical-register?
                       #:normalize-preg normalize-physical-register))
(define coal-alloc (allocate-registers coal-bir0 coal-prep))
(define coal-ac (car (allocated-module-codes coal-alloc)))
(define coal-c (allocated-code-code coal-ac))
(define coal-slot-alloc (allocated-code-slot-alloc coal-ac))
(define y-slot
  (for/first ([s (in-hash-keys (slot-allocation-regs coal-slot-alloc))]
              #:when (eq? (slot-name s) 'y))
    s))
(check-true (slot? y-slot))
(define y-home (hash-ref (slot-allocation-regs coal-slot-alloc) y-slot))
(define coal-asm
  (for*/first ([b (in-list (bir-code-blocks coal-c))]
               [i (in-list (bir-block-instrs b))]
               #:when (i-asm? i))
    i))
(define coal-colors (hash-ref (asm-allocation-colors (allocated-code-asm-alloc coal-ac)) coal-asm))
(check-equal? (color-for coal-colors 'a) y-home)

(printf "asm-unified coalesce: ok\n")

;; frame spill：21 个 temp 同时 live，超过可分配 GPR 数；未着色 temp
;; 进入新增的 raw spill 槽，发射时在每条指令前后 load/store。
(define n-spill 21)
(define spill-names
  (for/list ([i (in-range n-spill)]) (string->symbol (format "p~a" i))))
(define spill-bind-src
  (string-join (map (lambda (v) (format "(temp ~a (s64))" v)) spill-names) " "))
(define spill-instr-src
  (string-join
   (append
    (map (lambda (v) (format "(li ~a 0)" v)) spill-names)
    (map (lambda (v) (format "(add ~a ~a ~a)" v v v)) spill-names))
   " "))
(define spill-src
  (format "(module rt rt (provide underflow) (define-fun underflow () void (return)))
(module m rt
  (require rt)
  (bind-rt-entry main)
  (define-fun main () void
    (asm (bind (~a)) (effects) ~a)
    (return))
  (provide main))
(module l layout
  (region text (base #x80000000) (size #x1000) (align 4096) (flags r x))
  (region rodata (base #x80001000) (size #x1000) (align 4096) (flags r))
  (region data (base #x80002000) (size #x10000) (align 4096) (flags r w))
  (region bss (base #x80012000) (size #x1000) (align 4096) (flags r w))
  (entry (m main)))"
          spill-bind-src spill-instr-src))

(define spill-pa
  (analyze-program (expand-rt-program (read-syntax-string spill-src))))
(define spill-checked (hash-ref (program-analysis-checked spill-pa) 'm))
(define spill-bir0 (verify-module (lower-module spill-checked)))
(define spill-prep
  (prepare-asm-regions spill-bir0
                       #:effects vasm-instr-effects
                       #:physical-register? vasm-physical-register?
                       #:normalize-preg normalize-physical-register))
(define spill-alloc (allocate-registers spill-bir0 spill-prep))
(define spill-ac (car (allocated-module-codes spill-alloc)))
(define spill-c (allocated-code-code spill-ac))
(define spill-asm
  (for*/first ([b (in-list (bir-code-blocks spill-c))]
               [i (in-list (bir-block-instrs b))]
               #:when (i-asm? i))
    i))
(define spill-colors (hash-ref (asm-allocation-colors (allocated-code-asm-alloc spill-ac)) spill-asm))
(define spilled-targets
  (for/list ([(name target) (in-hash spill-colors)] #:when (slot? target)) target))
(check-true (pair? spilled-targets))
(check-true (> (frame-layout-size (bir-code-layout spill-c))
               (frame-layout-size (bir-code-layout (car (bir-module-codes spill-bir0))))))

(define spill-finished
  (lower-asm-regions spill-alloc spill-prep
                     #:native vasm-instr->native
                     #:spill-load asm-spill-load
                     #:spill-store asm-spill-store))
(for-each bir-check! (map machine-code-code (machine-module-codes spill-finished)))
(define spill-native?
  (for*/or ([mc (in-list (machine-module-codes spill-finished))]
            [c (in-list (list (machine-code-code mc)))]
            [b (in-list (bir-code-blocks c))]
            [i (in-list (bir-block-instrs b))]
            #:when (i-asm? i)
            [ai (in-list (i-asm-instrs i))]
            #:when (pair? (asm-instr-datum ai)))
    (memq (car (asm-instr-datum ai)) '(ld sd))))
(check-true (and spill-native? #t))

(printf "asm-unified spill: ok\n")

;; 1 + 2 + 4：spill 槽按 live range 复用；spilled vreg 连续使用时只在
;; 首次 load、最后 store，scratch 使用当前指令处空闲的 allocatable 寄存器。
(define all-regs (append asm-region-registers slot-home-registers))
(define all-fixed-names
  (for/list ([r (in-list all-regs)]) (string->symbol (format "g~a" (symbol->string r)))))
(define all-fixed-binds
  (string-join (map (lambda (v) (format "(temp ~a (s64))" v)) all-fixed-names) " "))
(define all-fixed-regs
  (string-join (map (lambda (v r) (format "(fixed-reg ~a ~a)" v r))
                    all-fixed-names all-regs)
               " "))

(define lazy-src
  (format "(module rt rt (provide underflow) (define-fun underflow () void (return)))
(module m rt
  (require rt)
  (bind-rt-entry main)
  (define-fun main () void
    (define-var (s64 y) 1)
    (asm (bind ((inout y a) ~a)) (effects) ~a
         (add a a a) (add a a a) (add a a a))
    (return))
  (provide main))
(module l layout
  (region text (base #x80000000) (size #x1000) (align 4096) (flags r x))
  (region rodata (base #x80001000) (size #x1000) (align 4096) (flags r))
  (region data (base #x80002000) (size #x10000) (align 4096) (flags r w))
  (region bss (base #x80012000) (size #x1000) (align 4096) (flags r w))
  (entry (m main)))"
          all-fixed-binds all-fixed-regs))
(define lazy-pa (analyze-program (expand-rt-program (read-syntax-string lazy-src))))
(define lazy-checked (hash-ref (program-analysis-checked lazy-pa) 'm))
(define lazy-bir0 (verify-module (lower-module lazy-checked)))
(define lazy-prep
  (prepare-asm-regions lazy-bir0
                       #:effects vasm-instr-effects
                       #:physical-register? vasm-physical-register?
                       #:normalize-preg normalize-physical-register))
(define lazy-alloc (allocate-registers lazy-bir0 lazy-prep))
(define lazy-ac (car (allocated-module-codes lazy-alloc)))
(define lazy-c (allocated-code-code lazy-ac))
(define lazy-asm
  (for*/first ([b (in-list (bir-code-blocks lazy-c))]
               [i (in-list (bir-block-instrs b))]
               #:when (i-asm? i))
    i))
(define lazy-colors (hash-ref (asm-allocation-colors (allocated-code-asm-alloc lazy-ac)) lazy-asm))
(check-true (slot? (color-for lazy-colors 'a)))
(define lazy-finished
  (lower-asm-regions lazy-alloc lazy-prep
                     #:native vasm-instr->native
                     #:spill-load asm-spill-load
                     #:spill-store asm-spill-store))
(define lazy-c*
  (machine-code-code (car (machine-module-codes lazy-finished))))
(define lazy-asm*
  (for*/first ([b (in-list (bir-code-blocks lazy-c*))]
               [i (in-list (bir-block-instrs b))]
               #:when (i-asm? i))
    i))
(define lazy-native
  (for/list ([ai (in-list (i-asm-instrs lazy-asm*))])
    (asm-instr-datum ai)))
(define (count-head h)
  (for/sum ([i (in-list lazy-native)]
            #:when (and (pair? i) (eq? (car i) h)))
    1))
;; 一次 load + 一次 store；不是每条 add 前后都 load/store。
(check-equal? (count-head 'ld) 1)
(check-equal? (count-head 'sd) 1)

;; 两个不相交 asm 的 spilled temp 复用同一个 frame spill 槽。
(define reuse-src
  (format "(module rt rt (provide underflow) (define-fun underflow () void (return)))
(module m rt
  (require rt)
  (bind-rt-entry main)
  (define-fun main () void
    (asm (bind ((temp t (s64)) ~a)) (effects) ~a (li t 1))
    (asm (bind ((temp t (s64)) ~a)) (effects) ~a (li t 2))
    (return))
  (provide main))
(module l layout
  (region text (base #x80000000) (size #x1000) (align 4096) (flags r x))
  (region rodata (base #x80001000) (size #x1000) (align 4096) (flags r))
  (region data (base #x80002000) (size #x10000) (align 4096) (flags r w))
  (region bss (base #x80012000) (size #x1000) (align 4096) (flags r w))
  (entry (m main)))"
          all-fixed-binds all-fixed-regs all-fixed-binds all-fixed-regs))
(define reuse-pa (analyze-program (expand-rt-program (read-syntax-string reuse-src))))
(define reuse-checked (hash-ref (program-analysis-checked reuse-pa) 'm))
(define reuse-bir0 (verify-module (lower-module reuse-checked)))
(define reuse-prep
  (prepare-asm-regions reuse-bir0
                       #:effects vasm-instr-effects
                       #:physical-register? vasm-physical-register?
                       #:normalize-preg normalize-physical-register))
(define reuse-alloc (allocate-registers reuse-bir0 reuse-prep))
(define reuse-ac (car (allocated-module-codes reuse-alloc)))
(define reuse-c (allocated-code-code reuse-ac))
(define reuse-asms
  (for*/list ([b (in-list (bir-code-blocks reuse-c))]
              [i (in-list (bir-block-instrs b))]
              #:when (i-asm? i))
    i))
(check-equal? (length reuse-asms) 2)
(define reuse-slots
  (for/list ([i (in-list reuse-asms)])
    (color-for (hash-ref (asm-allocation-colors (allocated-code-asm-alloc reuse-ac)) i) 't)))
(check-true (andmap slot? reuse-slots))
(check-true (eq? (car reuse-slots) (cadr reuse-slots)))

(printf "asm-unified reuse/lazy: ok\n")
