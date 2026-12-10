#lang racket/base

;; BIR → RV64 → 镜像（13 §5–§7）
;;
;; 本模块负责：BIR→native、帧寻址、scratch 分配、块切分、section 分组、镜像拼装。
;; 编码 / 尺寸 / label 绑定 / 段内布局交给 riscv-compiler（13 §1）。
;;
;; 4c 起分三步（14 §6）：
;;   collect-sections  : BIR + params        -> sections（无地址）
;;   measure-sections  : sections            -> (module, kind) -> 字节数（provisional 段）
;;   emit-image        : sections + image    -> 段字节 + flat 镜像
;; `measure` 与 `emit` 用同一份 section 内容，所以尺寸不会漂移。

(provide collect-sections
         measure-sections
         emit-image
         emit-program
         default-image-params
         (struct-out image-params)
         (struct-out b-section))

(require racket/list
         racket/match
         (file "/home/lu96/work/racket-s-compiler/riscv/riscv-compiler/api.rkt")
         "../layout/api.rkt"
         "../common/api.rkt")

(define (errorf fmt . args) (apply error 'rt-emit fmt args))

(struct image-params (code-base data-base bss-base bss-size heap-size target) #:transparent)

(define (default-image-params)
  (image-params #x80000000    ; text
                #x80008000    ; rodata + data
                #x8000C000    ; bss（含 arena/heap）
                #x4000        ; 16 KiB arena
                #x4000        ; 16 KiB heap
                target-rv64-all))

;; 立即数（changes/0010 §3）
(define UNDEFINED 35)

;; ---------------------------------------------------------------------------
;; section

;; key = (list module-path kind)；kind ∈ text | rodata | data | bss
;; blocks : text section 的 riscv-compiler block；items : 其它 section 的 data item
;; labels : 该 section 的所有 label chain（place 用；第一个是 section 头）
(struct b-section (key blocks items labels) #:transparent)

(define (kind->segment-kind k)
  (case k
    [(text) 'code]
    [(bss) 'hole]
    [else 'data]))

(define (module->key path kind) (list path kind))

(define (path-list p) (if (symbol? p) (list p) p))

;; ---------------------------------------------------------------------------
;; 小工具

(define (fits12? n) (and (exact-integer? n) (<= -2048 n 2047)))

(define (li-or-addi r n)
  (if (fits12? n) (list (list 'addi r 'x0 n)) (list (list 'li r n))))

(define (plus r base n)                       ; r ← base + n
  (cond
    [(zero? n) (list (list 'addi r base 0))]
    [(fits12? n) (list (list 'addi r base n))]
    [else (append (li-or-addi r n) (list (list 'add r r base)))]))

;; 当前函数的 BIR 槽 -> 物理寄存器 home（由 bir/slot-regs.rkt 计算）。
;; #f 表示所有槽按内存处理。
(define current-slot-regs (make-parameter #f))

(define (slot-home s)
  (define regs (current-slot-regs))
  (and regs (hash-ref regs s #f)))

(define (slot-load-mem r s)
  (define off (slot-off s))
  (if (fits12? off) (list (list 'ld r 's11 off))
      (append (plus r 's11 off) (list (list 'ld r r 0)))))

(define (slot-store-mem s r)                  ; r 不得是 t6（内存路径）
  (define off (slot-off s))
  (if (fits12? off) (list (list 'sd off 's11 r))
      (append (plus 't6 's11 off) (list (list 'sd 0 't6 r)))))

(define (slot-load r s)
  (define p (slot-home s))
  (cond
    [(and p (eq? p r)) '()]
    [p (list (list 'addi r p 0))]
    [else (slot-load-mem r s)]))

(define (slot-store s r)
  (define p (slot-home s))
  (cond
    [(and p (eq? p r)) '()]
    [p (list (list 'addi p r 0))]
    [else (slot-store-mem s r)]))

(define (load-mnemonic t)
  (cond
    [(not (int-type? t)) 'ld]
    [(= 8 (type-size t)) 'ld]
    [(= 4 (type-size t)) (if (signed-type? t) 'lw 'lwu)]
    [(= 2 (type-size t)) (if (signed-type? t) 'lh 'lhu)]
    [else (if (signed-type? t) 'lb 'lbu)]))

(define (store-mnemonic t)
  (cond
    [(not (int-type? t)) 'sd]
    [(= 8 (type-size t)) 'sd]
    [(= 4 (type-size t)) 'sw]
    [(= 2 (type-size t)) 'sh]
    [else 'sb]))

;; ---------------------------------------------------------------------------
;; collect：BIR -> sections（无地址）

(define (code-module c) (drop-right (bir-code-label c) 1))
(define (global-module g) (drop-right (bir-global-label g) 1))

(define (collect-sections m params entry-name [has-image? #t] [image #f])
  (define codes (bir-module-codes m))
  (define globals (bir-module-globals m))
  (define entry (findf (lambda (c) (eq? (key-name (bir-code-sym c)) entry-name)) codes))
  (unless entry (errorf "no entry function named ~a" entry-name))
  (unless (null? (bir-code-params entry))
    (errorf "v1 slice: entry function must take no parameters"))

  ;; 模块顺序：先 code，再只有全局槽的模块；去重并保持首次出现序。
  (define module-order
    (let ([seen (make-hash)] [out '()])
      (for ([p (in-list (append (map code-module codes)
                                (map global-module globals)))])
        (unless (hash-has-key? seen p)
          (hash-set! seen p #t)
          (set! out (cons p out))))
      (reverse out)))

  (define codes-by-module
    (for/fold ([h (make-hash)]) ([c (in-list codes)])
      (hash-update! h (code-module c) (lambda (xs) (cons c xs)) '())
      h))
  (define globals-by-module
    (for/fold ([h (make-hash)]) ([g (in-list globals)])
      (hash-update! h (global-module g) (lambda (xs) (cons g xs)) '())
      h))

  (define by-sym (for/hash ([c (in-list codes)]) (values (bir-code-sym c) c)))
  (define by-label (for/hash ([c (in-list codes)]) (values (bir-code-label c) c)))
  (define desc-of (make-hash))
  (for ([c (in-list codes)])
    (hash-set! desc-of (bir-code-sym c) (append (bir-code-label c) '(desc))))

  (define sections
    (append
     (list (make-boot-text entry params by-label))
     (append* (for/list ([p (in-list module-order)])
                (module-sections p
                                 (reverse (hash-ref codes-by-module p '()))
                                 (reverse (hash-ref globals-by-module p '()))
                                 by-sym desc-of has-image? image)))
     (list (make-boot-bss params))))
  (values sections (cons '(d boot) module-order)))

;; ---- 每类 section 的构造（保持扁平，避免深嵌套）

;; 把 section 头加在第一个 code block 的 label 列表上。
(define (add-section-head head blocks)
  (match blocks
    [(cons (cons 'block (cons labels instrs)) rest)
     (cons (cons 'block (cons (cons head labels) instrs)) rest)]
    [_ (errorf "section has no code block for head ~a" head)]))

(define (make-boot-text entry params by-label)
  (define head '(d boot text))
  (b-section (list '(d boot) 'text)
             (add-section-head head (emit-start entry params by-label))
             '() (list head)))

(define (make-data-b-section key head items)
  (b-section key '() items (cons head (data-item-labels items))))

(define (make-boot-bss params)
  (define head '(d boot bss))
  (define items
    (list (cons 'label head)
          (cons 'label '(d arena)) (list 'align 16)
          (list 'reserve (image-params-bss-size params))
          (cons 'label '(d heap)) (list 'align 16)
          (list 'reserve (image-params-heap-size params))))
  (make-data-b-section (list '(d boot) 'bss) head items))

(define (module-sections p codes globals by-sym desc-of has-image? image)
  (filter values
          (list (make-text-section p codes by-sym desc-of has-image? image)
                (make-rodata-section p codes desc-of)
                (make-data-section p globals)
                (make-bss-section p globals))))

(define (make-text-section p codes by-sym desc-of has-image? image)
  (and (pair? codes)
       (let* ([head (append p '(text))]
              [blocks (append* (for/list ([c (in-list codes)])
                                 (segments->blocks (bir-code-label c)
                                                   (emit-bir-code c by-sym desc-of image has-image?))))])
         (b-section (list p 'text) (add-section-head head blocks) '() (list head)))))

(define (make-rodata-section p codes desc-of)
  (and (pair? codes)
       (let* ([head (append p '(rodata))]
              [items (append (list (cons 'label head))
                             (append* (for/list ([c (in-list codes)])
                                        (code-desc-items c desc-of))))])
         (make-data-b-section (list p 'rodata) head items))))

(define (code-desc-items c desc-of)
  (define d (hash-ref desc-of (bir-code-sym c)))
  (define l (bir-code-layout c))
  (append
   (list (list 'align 8) (cons 'label d))
   (list (list 'value 8 (bir-code-label c))
         (list 'value 8 (frame-layout-size l))
         (list 'value 8 (append (bir-code-label c) '(layout)))
         (list 'value 8 (length (bir-code-params c)))
         (list 'value 8 0)
         (list 'value 8 0))
   (list (list 'align 8) (cons 'label (append (bir-code-label c) '(layout))))
   (list (list 'value 8 (frame-layout-size l))
         (list 'value 8 8)
         (list 'value 8 (frame-layout-ptr-base l))
         (list 'value 8 (frame-layout-ptr-n l))
         (list 'value 8 (frame-layout-raw-base l))
         (list 'value 8 (frame-layout-raw-n l))
         (list 'value 8 (frame-layout-val-base l))
         (list 'value 8 (frame-layout-val-n l))
         (list 'value 8 (frame-layout-n-param l))
         (list 'value 8 (frame-layout-flags l)))
   (for/list ([off (in-list (frame-layout-param-slots l))])
     (list 'value 8 off))))

(define (make-data-section p globals)
  (define gs (filter (lambda (g) (bir-global-init g)) globals))
  (and (pair? gs)
       (let* ([head (append p '(data))]
              [items (append (list (cons 'label head))
                             (append* (for/list ([g (in-list gs)])
                                        (list (list 'align 8)
                                              (cons 'label (bir-global-label g))
                                              (list 'value 8 (bir-global-init g))))))])
         (make-data-b-section (list p 'data) head items))))

(define (make-bss-section p globals)
  (define gs (filter (lambda (g) (not (bir-global-init g))) globals))
  (and (pair? gs)
       (let* ([head (append p '(bss))]
              [items (append (list (cons 'label head))
                             (append* (for/list ([g (in-list gs)])
                                        (list (list 'align 8)
                                              (cons 'label (bir-global-label g))
                                              (list 'reserve 8)))))])
         (make-data-b-section (list p 'bss) head items))))

;; data item 中的全部 label（用于 place）
(define (data-item-labels items)
  (for/list ([it (in-list items)]
             #:when (and (pair? it) (eq? (car it) 'label)))
    (cdr it)))

;; ---------------------------------------------------------------------------
;; measure：sections -> (module kind) -> size

(define (code-form blocks) `(code (blocks ,@blocks) (falls)))

(define (measure-sections sections params target)
  (define code (code-form (append* (for/list ([s (in-list sections)]
                                              #:when (eq? (cadr (b-section-key s)) 'text))
                                     (b-section-blocks s)))))
  (define data-items (append* (for/list ([s (in-list sections)]
                                         #:when (not (eq? (cadr (b-section-key s)) 'text)))
                                (b-section-items s))))
  ;; 一个 kind 一个段；地址无关紧要，只要互不重叠、足够大
  (define spec
    `((origin #x10000000)
      (segments
       (segment (name text) (kind code) (start #x10000000) (end #x14000000) (align 16))
       (segment (name data) (kind data) (start #x20000000) (end #x24000000) (align 16))
       (segment (name bss) (kind hole) (start #x30000000) (size #x4000000) (align 16)))
      (place text ,@(text-heads sections))
      (place data ,@(append* (for/list ([s (in-list sections)]
                                        #:when (memq (cadr (b-section-key s)) '(rodata data)))
                               (b-section-labels s))))
      (place bss ,@(append* (for/list ([s (in-list sections)]
                                       #:when (eq? (cadr (b-section-key s)) 'bss))
                              (b-section-labels s))))))
  (define measured (layout-program target code data-items spec))
  (define anchors (cdr (assq 'anchors (cdr measured))))
  (define seg-sizes
    (for/hash ([seg (in-list (cdr (assq 'segments (cdr measured))))])
      (values (cadr (assq 'name (cdr seg))) (cadr (assq 'size (cdr seg))))))
  (define offset-of
    (for/hash ([a (in-list anchors)])
      (match-define (list 'anchor chain segname off) a)
      (values chain off)))
  (define sizes (make-hash))
  (for ([segname (in-list '(text data bss))])
    (define secs (filter (lambda (s) (segment-of s segname)) sections))
    (define infos
      (sort (for/list ([s (in-list secs)])
              (define o (hash-ref offset-of (car (b-section-labels s)) #f))
              (and o (list o (b-section-key s))))
            < #:key car))
    (let loop ([is (filter values infos)])
      (cond
        [(null? is) (void)]
        [(null? (cdr is))
         (hash-set! sizes (cadar is) (- (hash-ref seg-sizes segname) (caar is)))]
        [else
         (hash-set! sizes (cadar is) (- (caadr is) (caar is)))
         (loop (cdr is))])))
  sizes)

(define (text-heads sections)
  (for/list ([s (in-list sections)] #:when (eq? (cadr (b-section-key s)) 'text))
    (car (b-section-labels s))))

;; section 落在哪个 provisional 段
(define (segment-of s segname)
  (case (cadr (b-section-key s))
    [(text) (eq? segname 'text)]
    [(rodata data) (eq? segname 'data)]
    [(bss) (eq? segname 'bss)]
    [else #f]))

;; ---------------------------------------------------------------------------
;; emit

(define (build-program m params entry-name image sections)
  (define secs
    (cond
      [sections sections]
      [else (let-values ([(collected _order)
                         (collect-sections m params entry-name (and image #t) image)])
              collected)]))
  (define ordered (ordered-sections secs image))
  (define spec (make-final-spec params image ordered))
  (define code
    (code-form (append* (for/list ([s (in-list ordered)]
                                   #:when (eq? (cadr (b-section-key s)) 'text))
                          (b-section-blocks s)))))
  (define data-items
    (append* (for/list ([s (in-list ordered)]
                        #:when (not (eq? (cadr (b-section-key s)) 'text)))
               (b-section-items s))))
  (compile (image-params-target params)
           (list (cons 'code code)
                 (cons 'data-items data-items)
                 (cons 'layout-spec spec))
           core-flow))

(define (emit-image m [params (default-image-params)] [entry-name 'main] #:image [image #f]
                    #:sections [sections #f])
  (define build (build-program m params entry-name image sections))
  (values (build->flat-image build)
          (entry-address params image)
          build))

(define (emit-program m [params (default-image-params)] [entry-name 'main] #:image [image #f]
                      #:sections [sections #f])
  (build-program m params entry-name image sections))

(define (entry-address params image)
  (define text (and image (layout-region image 'text)))
  (if text (region-base text) (image-params-code-base params)))

;; image 存在时按 layout 的 section 顺序（= 地址分配顺序）；否则用 collect 顺序。
(define (ordered-sections sections image)
  (cond
    [(not image) sections]
    [else
     (define order (for/list ([s (in-list (layout-sections image))])
                     (module->key (path-list (section-module s)) (section-kind s))))
     (define order-set (for/hash ([k (in-list order)]) (values k #t)))
     (define by-key (for/hash ([s (in-list sections)]) (values (b-section-key s) s)))
     ;; E7：layout 是 section 顺序的唯一真值来源；双向都必须一致。
     (for ([s (in-list sections)])
       (unless (hash-has-key? order-set (b-section-key s))
         (errorf "collected section is not placed by layout: ~a" (b-section-key s))))
     (for/list ([k (in-list order)])
       (or (hash-ref by-key k #f)
           (errorf "layout places a section with no items: ~a" k)))]))

;; ---------------------------------------------------------------------------
;; 块切分：跳转目标必须是块头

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

;; ---------------------------------------------------------------------------
;; 一个 BIR code

(define (emit-bir-code c by-sym desc-of image has-image?)
  (define layout (bir-code-layout c))
  (define size (frame-layout-size layout))
  (define all-slots (frame-layout-slots layout))
  (define (label-chain id) (append (bir-code-label c) (list 'l id)))
  (define val-slots
    (sort (filter (lambda (s) (eq? (slot-region s) 'value)) all-slots)
          < #:key slot-off))
  (parameterize ([current-slot-regs (bir-code-regs c)])
    (define val-prologue
      (append* (for/list ([s (in-list val-slots)])
                 (append (li-or-addi 't0 UNDEFINED) (slot-store s 't0)))))
    ;; 参数槽如果分配了 home 寄存器，入口从帧槽装入。
    (define param-prologue
      (append*
       (for/list ([off (in-list (frame-layout-param-slots layout))])
         (define s (findf (lambda (sl) (= (slot-off sl) off)) all-slots))
         (define p (and s (slot-home s)))
         (if p (slot-load-mem p s) '()))))
    (define body
      (append* (for/list ([i (in-list (bir-code-instrs c))])
                 (emit-bir i size by-sym desc-of label-chain image has-image?))))
    (append val-prologue param-prologue body)))

;; li 的字节数随值变化；补 nop 到固定 16B，保证 measure 与 encode 尺寸一致（E2/E8）
(define (emit-address-const value)
  (define insn (list 'li 't0 value))
  (define n (instruction-size insn #:word-size 'rv64))
  (define target (cond [(<= n 16) 16] [(<= n 40) 40] [else (errorf "address constant too wide: ~x" value)]))
  (append (list insn) (make-list (quotient (- target n) 4) '(nop))))

(define (emit-bir i size by-sym desc-of label-chain image has-image?)
  (cond
    [(i-label? i) (list i)]
    [(i-jump? i) (list (list 'jal 'x0 (label-chain (i-jump-id i))))]
    [(i-brz? i) (append (slot-load 't0 (i-brz-a i))
                        (list (list 'beq (label-chain (i-brz-id i)) 't0 'x0)))]
    [(i-brnz? i) (append (slot-load 't0 (i-brnz-a i))
                         (list (list 'bne (label-chain (i-brnz-id i)) 't0 'x0)))]
    [(i-const? i)
     (define op (i-const-op i))
     (append (cond
               [(exact-integer? op) (li-or-addi 't0 op)]
               [(eq? (car op) 'image)
                ;; 固定宽度（16B）：地址值不影响尺寸，measure 与 encode 一致
                (unless has-image?
                  (errorf "layout symbol ~a used without an layout module" (cdr op)))
                (define addr (if image
                                 (or (layout-symbol-address image (cdr op))
                                     (errorf "layout symbol not found: ~a" (cdr op)))
                                 0))
                (emit-address-const addr)]
               [else (list (list 'la-pcrel 't0 (cdr op)))])
             (slot-store (i-const-dst i) 't0))]
    [(i-mov? i) (append (slot-load 't0 (i-mov-src i)) (slot-store (i-mov-dst i) 't0))]
    [(i-binop? i) (emit-binop i)]
    [(i-norm? i) (emit-norm i)]
    [(i-cmp? i) (emit-cmp i)]
    [(i-load? i) (emit-load i)]
    [(i-store? i) (emit-store i)]
    [(i-addrof? i) (append (plus 't0 's11 (slot-off (i-addrof-slot i)))
                           (slot-store (i-addrof-dst i) 't0))]
    [(i-addr? i)
     (append (slot-load 't0 (i-addr-base i))
             (match (i-addr-off i)
               [(? exact-integer? n) (if (zero? n) '() (append (li-or-addi 't1 n) (list (list 'add 't0 't0 't1))))]
               [s (append (slot-load 't1 s) (list (list 'add 't0 't0 't1)))])
             (slot-store (i-addr-dst i) 't0))]
    [(i-global-get? i)
     (append (list (list 'la-pcrel 't0 (i-global-get-label i)) (list 'ld 't0 't0 0))
             (slot-store (i-global-get-dst i) 't0))]
    [(i-global-set? i)
     (append (slot-load 't1 (i-global-set-src i))
             (list (list 'la-pcrel 't0 (i-global-set-label i)) (list 'sd 0 't0 't1)))]
    [(i-call? i) (emit-call i size by-sym desc-of label-chain)]
    [(i-call-ptr? i) (emit-call-ptr i size label-chain)]
    [(i-tailcall? i) (emit-tailcall i size by-sym)]
    [(i-tailcall-ptr? i) (emit-tailcall-ptr i size label-chain)]
    [(i-ret? i)
     (append (if (i-ret-value i) (slot-load 'a0 (i-ret-value i)) '())
             (list (list 'ld 't1 's11 0)
                   (list 'ld 't2 's11 16)
                   (list 'add 's11 's7 't2)
                   (list 'jalr 'x0 't1 0)))]
    [(i-alloc? i)
     (append (if (exact-integer? (i-alloc-size i))
                 (list (list 'addi 't0 's10 (i-alloc-size i)))
                 (append (slot-load 't1 (i-alloc-size i)) (list (list 'add 't0 's10 't1))))
             (slot-store (i-alloc-dst i) 't0)
             (list (list 'addi 's10 't0 0)))]
    [(i-trap? i) (list (list 'jump-auipc-jalr 'x0 't6 '(rt trap)))]
    [(i-asm? i) (emit-asm i)]
    [(i-spill? i)
     (define s (i-spill-slot i))
     (define p (slot-home s))
     (if p (slot-store-mem s p) '())]
    [(i-reload? i)
     (define s (i-reload-slot i))
     (define p (slot-home s))
     (if p (slot-load-mem p s) '())]
    [else (errorf "cannot emit: ~a" i)]))

(define (emit-binop i)
  (define op (i-binop-op i))
  (define a (i-binop-a i))
  (define b (i-binop-b i))
  (define mneu
    (case op
      [(add) 'add] [(sub) 'sub] [(*) 'mul]
      [(div) 'div] [(rem) 'rem]
      [(divu) 'divu] [(remu) 'remu]
      [(and) 'and] [(or) 'or] [(xor) 'xor]
      [(shl) 'sll] [(shr) 'srl] [(sar) 'sra]
      [else (errorf "unknown binop ~a" op)]))
  (append
   (if (exact-integer? a) (li-or-addi 't0 a) (slot-load 't0 a))
   (if (exact-integer? b) (li-or-addi 't1 b) (slot-load 't1 b))
   (list (list mneu 't2 't0 't1))
   (slot-store (i-binop-dst i) 't2)))

(define (emit-cmp i)
  (define cc (i-cmp-cc i))
  (define a (i-cmp-a i))
  (define b (i-cmp-b i))
  (define seq
    (case cc
      [(eq) '((sub t2 t0 t1) (sltiu t2 t2 1))]
      [(ne) '((sub t2 t0 t1) (sltu t2 x0 t2))]
      [(lt) '((slt t2 t0 t1))]
      [(ge) '((slt t2 t0 t1) (xori t2 t2 1))]
      [(gt) '((slt t2 t1 t0))]
      [(le) '((slt t2 t1 t0) (xori t2 t2 1))]
      [(ltu) '((sltu t2 t0 t1))]
      [(geu) '((sltu t2 t0 t1) (xori t2 t2 1))]
      [(gtu) '((sltu t2 t1 t0))]
      [(leu) '((sltu t2 t1 t0) (xori t2 t2 1))]
      [else (errorf "unknown cmp ~a" cc)]))
  (append
   (if (exact-integer? a) (li-or-addi 't0 a) (slot-load 't0 a))
   (if (exact-integer? b) (li-or-addi 't1 b) (slot-load 't1 b))
   seq
   (slot-store (i-cmp-dst i) 't2)))

;; 把 src 的低 width 位按 signed? 规范化到 64 位寄存器，再存回 dst。
;; width = 64 时是 no-op；backend 不解释 type 的其它属性。
(define (emit-norm i)
  (define t (i-norm-type i))
  (define w (bnum-width t))
  (unless (and w (memq w '(8 16 32 64)))
    (errorf "i-norm: expected a bnum type, got ~a" t))
  (define sh (- 64 w))
  (append
   (slot-load 't0 (i-norm-src i))
   (if (zero? sh)
       '()
       (list (list 'slli 't0 't0 sh)
             (list (if (bnum-signed? t) 'srai 'srli) 't0 't0 sh)))
   (slot-store (i-norm-dst i) 't0)))

(define (emit-load i)
  (define t (i-load-type i))
  (define off (i-load-off i))
  (append
   (slot-load 't0 (i-load-addr i))
   (cond
     [(and (exact-integer? off) (zero? off)) '()]
     [(exact-integer? off) (append (li-or-addi 't1 off) (list (list 'add 't0 't0 't1)))]
     [else (append (slot-load 't1 off) (list (list 'add 't0 't0 't1)))])
   (list (list (load-mnemonic t) 't1 't0 0))
   (slot-store (i-load-dst i) 't1)))

(define (emit-store i)
  (define t (i-store-type i))
  (define off (i-store-off i))
  (append
   (slot-load 't0 (i-store-addr i))
   (cond
     [(and (exact-integer? off) (zero? off)) '()]
     [(exact-integer? off) (append (li-or-addi 't1 off) (list (list 'add 't0 't0 't1)))]
     [else (append (slot-load 't1 off) (list (list 'add 't0 't0 't1)))])
   (slot-load 't2 (i-store-src i))
   (list (list (store-mnemonic t) 0 't0 't2))))

(define (emit-call i size by-sym desc-of label-chain)
  (define callee (hash-ref by-sym (i-call-sym i)
                           (lambda () (errorf "call to unknown code ~a" (i-call-sym i)))))
  (define ret-id (i-call-ret-id i))
  (define ret-chain (label-chain ret-id))
  (append
   (plus 't0 's11 size)
   (list (list 'la-pcrel 't1 ret-chain)
         (list 'sd 0 't0 't1)
         (list 'la-pcrel 't1 (append (bir-code-label callee) '(layout)))
         (list 'sd 8 't0 't1)
         (list 'sub 't1 's11 's7)
         (list 'sd 16 't0 't1))
   (append*
    (for/list ([r (in-list (i-call-rands i))] [p (in-list (bir-code-params callee))])
      (append (slot-load 't1 r)
              (plus 't2 't0 (slot-off p))
              (list (list 'sd 0 't2 't1)))))
   (list (list 'addi 's11 't0 0))
   (list (list 'jump-auipc-jalr 'x0 't3 (bir-code-label callee)))
   (list (i-label ret-id))
   (if (i-call-dst i) (slot-store (i-call-dst i) 'a0) '())))


(define (emit-asm i)
  (define binds (i-asm-bind i))
  (append
   (append*
    (for/list ([b (in-list binds)] #:when (memq (cadr b) '(in inout)))
      (define preg (car b))
      (define slot (caddr b))
      (if slot (slot-load preg slot) '())))
   (append*
    (for/list ([ins (in-list (i-asm-instrs i))])
      (if (and (pair? ins) (eq? (car ins) 'fixed-reg)) '() (list ins))))
   (append*
    (for/list ([b (in-list binds)] #:when (memq (cadr b) '(out inout)))
      (define preg (car b))
      (define slot (caddr b))
      (if slot (slot-store slot preg) '())))))

(define (emit-tailcall i size by-sym)
  (define callee (hash-ref by-sym (i-tailcall-sym i)
                           (lambda () (errorf "tailcall to unknown code ~a" (i-tailcall-sym i)))))
  (define target-layout (bir-code-layout callee))
  (define target-size (frame-layout-size target-layout))
  (when (> target-size size)
    (errorf "tailcall target frame ~a > caller frame ~a" target-size size))
  (append
   ;; 覆盖本帧 layout；返回地址与父帧偏移属于目标帧，保持不变。
   (list (list 'la-pcrel 't1 (append (bir-code-label callee) '(layout)))
         (list 'sd 8 's11 't1))
   ;; 参数已由 lower 搬到高位临时槽；升序写入 callee 参数槽。
   (append*
    (for/list ([r (in-list (i-tailcall-rands i))]
               [p (in-list (bir-code-params callee))])
      (append (slot-load 't1 r)
              (plus 't2 's11 (slot-off p))
              (list (list 'sd 0 't2 't1)))))
   (list (list 'jump-auipc-jalr 'x0 't3 (bir-code-label callee)))))

;; 间接调用：target 是 code-desc 地址（lambda-ptr）。
;; code-desc: entry +0, frame-size +8, layout-ptr +16
;; layout:    n-param +64, param-slot[0] +80, param-slot[i] +80+8*i
(define (layout-param-offset-insns dst rlay idx)
  (define off (+ 80 (* 8 idx)))
  (cond
    [(fits12? off) (list (list 'ld dst rlay off))]
    [else (append (li-or-addi dst off)
                  (list (list 'add dst rlay dst))
                  (list (list 'ld dst dst 0)))]))

(define (emit-call-ptr i size label-chain)
  (define ret-chain (label-chain (i-call-ptr-ret-id i)))
  (append
   (slot-load 't4 (i-call-ptr-target i))
   (plus 't0 's11 size)
   (list (list 'la-pcrel 't1 ret-chain)
         (list 'sd 0 't0 't1)
         (list 'ld 't5 't4 16)
         (list 'sd 8 't0 't5)
         (list 'sub 't1 's11 's7)
         (list 'sd 16 't0 't1))
   (append*
    (for/list ([r (in-list (i-call-ptr-rands i))]
               [idx (in-naturals)])
      (append (slot-load 't1 r)
              (layout-param-offset-insns 't2 't5 idx)
              (list (list 'add 't2 't0 't2)
                    (list 'sd 0 't2 't1)))))
   (list (list 'addi 's11 't0 0)
         (list 'ld 't3 't4 0)
         (list 'jalr 'x0 't3 0)
         (i-label (i-call-ptr-ret-id i)))
   (if (i-call-ptr-dst i) (slot-store (i-call-ptr-dst i) 'a0) '())))

(define (emit-tailcall-ptr i size label-chain)
  (define fallback-chain (label-chain (i-tailcall-ptr-fallback-id i)))
  (define ret-chain (label-chain (i-tailcall-ptr-ret-id i)))
  (define (copy-args base)
    (append*
     (for/list ([r (in-list (i-tailcall-ptr-rands i))]
                [idx (in-naturals)])
       (append (slot-load 't1 r)
               (layout-param-offset-insns 't2 't5 idx)
               (list (list 'add 't2 base 't2)
                     (list 'sd 0 't2 't1))))))
  (append
   ;; t4 = code-desc, t5 = layout, t0 = target frame size, t1 = my frame size
   (slot-load 't4 (i-tailcall-ptr-target i))
   (list (list 'ld 't5 't4 16)
         (list 'ld 't0 't4 8))
   (li-or-addi 't1 size)
   (list (list 'sltu 't2 't1 't0)
         (list 'branch-auipc-jalr 't6 'bne 't2 'x0 fallback-chain))
   ;; 目标帧 <= 当前帧：就地重建。
   (list (list 'sd 8 's11 't5))
   (copy-args 's11)
   (list (list 'ld 't3 't4 0)
         (list 'jalr 'x0 't3 0))
   ;; 目标帧更大：普通调用，返回后再执行当前函数的返回。
   (list (i-label (i-tailcall-ptr-fallback-id i)))
   (plus 't0 's11 size)
   (list (list 'la-pcrel 't1 ret-chain)
         (list 'sd 0 't0 't1)
         (list 'sd 8 't0 't5)
         (list 'sub 't1 's11 's7)
         (list 'sd 16 't0 't1))
   (copy-args 't0)
   (list (list 'addi 's11 't0 0)
         (list 'ld 't3 't4 0)
         (list 'jalr 'x0 't3 0)
         (i-label (i-tailcall-ptr-ret-id i))
         (list 'ld 't1 's11 0)
         (list 'ld 't2 's11 16)
         (list 'add 's11 's7 't2)
         (list 'jalr 'x0 't1 0))))

;; ---------------------------------------------------------------------------
;; _start（boot glue；阶段 5 已尽量交给 runtime/）

(define (emit-start entry params by-label)
  (define echain (bir-code-label entry))
  (define elayout (append echain '(layout)))
  (define uart #x10000000)              ; boot glue：QEMU virt 16550；阶段 5b 移进 runtime/
  (define put-char (hash-ref by-label '(rt put-char)
                             (lambda () (errorf "runtime library missing (rt put-char)"))))
  (define exit-fn (hash-ref by-label '(rt exit)
                            (lambda () (errorf "runtime library missing (rt exit)"))))
  (define pc-layout (bir-code-layout put-char))
  (define pc-params (frame-layout-param-slots pc-layout))
  (define (param i) (list-ref pc-params i))
  (define arena-size (image-params-bss-size params))
  (define heap-size (image-params-heap-size params))
  (define banner
    (append
     (list (list 'addi 't0 's11 24)
           (list 'la-pcrel 't1 '(_start banner-done))
           (list 'sd 0 't0 't1)
           (list 'la-pcrel 't1 (append (bir-code-label put-char) '(layout)))
           (list 'sd 8 't0 't1)
           (list 'sub 't1 's11 's7)
           (list 'sd 16 't0 't1)
           (list 'li 't1 uart)
           (list 'sd (param 0) 't0 't1)
           (list 'li 't1 72)
           (list 'sd (param 1) 't0 't1)
           (list 'addi 's11 't0 0)
           (list 'jump-auipc-jalr 'x0 't3 (bir-code-label put-char)))))
  (define body
    (append
     (list
      (list 'la-pcrel 't0 '(d arena))
      (list 'addi 's7 't0 0)
      (list 'addi 's11 't0 64)
      (list 'la-pcrel 't1 '(rt underflow))
      (list 'sd 0 's11 't1)
      (list 'sd 16 's11 'x0)
      (list 'sd 8 's11 'x0)
      (list 'li 't2 arena-size)
      (list 'add 's8 't0 't2)
      (list 'la-pcrel 's10 '(d heap))
      (list 'li 't2 heap-size)
      (list 'add 's9 's10 't2))
     banner))
  (define main-call
    (list
     (list 'addi 't0 's11 24)
     (list 'la-pcrel 't1 '(_start done))
     (list 'sd 0 't0 't1)
     (list 'la-pcrel 't1 elayout)
     (list 'sd 8 't0 't1)
     (list 'sub 't1 's11 's7)
     (list 'sd 16 't0 't1)
     (list 'addi 's11 't0 0)
     (list 'jump-auipc-jalr 'x0 't3 echain)))
  (list
   (cons 'block (cons '((_start)) body))
   (cons 'block (cons '((_start banner-done)) main-call))
   (cons 'block (cons '((_start done))
         (append
          (list (list 'addi 't0 's11 24)
                (list 'la-pcrel 't1 '(_start done))
                (list 'sd 0 't0 't1)
                (list 'la-pcrel 't1 (append (bir-code-label exit-fn) '(layout)))
                (list 'sd 8 't0 't1)
                (list 'sub 't1 's11 's7)
                (list 'sd 16 't0 't1)
                (list 'li 't1 uart)
                (list 'sd (car (frame-layout-param-slots (bir-code-layout exit-fn))) 't0 't1)
                (list 'addi 's11 't0 0))
          (list (list 'jump-auipc-jalr 'x0 't6 (bir-code-label exit-fn))))))))

;; ---------------------------------------------------------------------------
;; layout-spec 与镜像

(define (region->segment-kind r)
  (cond
    [(memq 'x (region-flags r)) 'code]
    [(eq? (region-name r) 'bss) 'hole]
    [else 'data]))

(define (section-place-labels s)
  (if (eq? (cadr (b-section-key s)) 'text)
      (list (car (b-section-labels s)))
      (b-section-labels s)))

(define (make-final-spec params image sections)
  (cond
    [image
     (define regions (for/list ([n (in-list (layout-region-order image))])
                       (layout-region image n)))
     (define segs
       (for/list ([r (in-list regions)])
         (define kind (region->segment-kind r))
         (list 'segment (list 'name (region-name r))
               (list 'kind kind)
               (list 'start (region-base r))
               (if (eq? kind 'hole)
                   (list 'size (region-size r))
                   (list 'end (region-end r)))
               (list 'align (region-align r)))))
     (define places
       (filter values
               (for/list ([r (in-list regions)])
                 (define labels
                   (append*
                    (for/list ([s (in-list sections)]
                               #:when (equal? (section->region-name s image) (region-name r)))
                      (section-place-labels s))))
                 (and (pair? labels) (cons 'place (cons (region-name r) labels))))))
     `((origin ,(region-base (car regions)))
       (segments ,@segs)
       ,@places)]
    [else
     ;; 没有 layout：按 section 的度量结果顺序排 text / data / bss
     (define m (measure-sections sections params (image-params-target params)))
     (define (bytes-of kind)
       (for/fold ([n 0]) ([s (in-list sections)] #:when (eq? (cadr (b-section-key s)) kind))
         (+ n (hash-ref m (b-section-key s) 0))))
     (define code-base (image-params-code-base params))
     (define text-end (+ code-base (align-up (bytes-of 'text) 16)))
     (define data-base text-end)
     (define data-end (+ data-base (align-up (+ (bytes-of 'rodata) (bytes-of 'data)) 16)))
     (define bss-base data-end)
     (define bss-size (max (+ (bytes-of 'bss) (image-params-bss-size params)
                              (image-params-heap-size params))
                           16))
     `((origin ,code-base)
       (segments
        (segment (name text) (kind code) (start ,code-base) (end ,text-end) (align 16))
        (segment (name data) (kind data) (start ,data-base) (end ,data-end) (align 16))
        (segment (name bss) (kind hole) (start ,bss-base) (size ,bss-size) (align 16)))
       (place text ,@(text-heads sections))
       (place data ,@(append* (for/list ([s (in-list sections)]
                                         #:when (memq (cadr (b-section-key s)) '(rodata data)))
                                (b-section-labels s))))
       (place bss ,@(append* (for/list ([s (in-list sections)]
                                        #:when (eq? (cadr (b-section-key s)) 'bss))
                               (b-section-labels s)))))]))

(define (section->region-name s image)
  (define sec (layout-section image (path-list (car (b-section-key s))) (cadr (b-section-key s))))
  (unless sec
    (errorf "layout has no section for ~a" (b-section-key s)))
  (section-region sec))

(define (build->flat-image build)
  (define segs (filter (lambda (x) (and (pair? x) (eq? (car x) 'segment))) (cdr build)))
  (define with-bytes (filter (lambda (s) (bytes? (cadr (assq 'bytes (cdr s))))) segs))
  (unless (pair? with-bytes)
    (errorf "image has no bytes to emit"))
  (define base (apply min (map (lambda (s) (cadr (assq 'start (cdr s)))) with-bytes)))
  (define end (apply max (map (lambda (s)
                                (define st (cadr (assq 'start (cdr s))))
                                (define bs (cadr (assq 'bytes (cdr s))))
                                (+ st (bytes-length bs)))
                              with-bytes)))
  (define out (make-bytes (- end base) 0))
  (for ([s (in-list with-bytes)])
    (define st (cadr (assq 'start (cdr s))))
    (define bs (cadr (assq 'bytes (cdr s))))
    (bytes-copy! out (- st base) bs))
  out)
