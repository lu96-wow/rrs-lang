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
         code-offset-map
         code-positions
         positions-by-source
         asm-listing
         (struct-out code-position)
         (struct-out native-line)
         (struct-out image-params)
         (struct-out b-section))

(require racket/list
         racket/match
         (file "/home/lu96/work/racket-s-compiler/riscv/riscv-compiler/api.rkt")
         "../layout/api.rkt"
         "../common/api.rkt")

(define (errorf fmt . args) (apply error 'rt-emit fmt args))

(struct image-params (code-base data-base bss-base arena-size heap-size target) #:transparent)
;; arena-size / heap-size 是静态 boot data 里的 arena/heap 容量。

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
(struct b-section (key blocks items labels marks) #:transparent)

;; emit 内部的一条 native 指令：所属 BIR 指令内的相对偏移 + 指令 datum + source。
;; marks 的 lines 用这个结构，而不是弱类型 tuple；编码边界仍然只消费 datum。
(struct native-line (rel datum src) #:transparent)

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

;; 当前 BIR 指令处的 home 表；#f 回退到 current-slot-regs。
;; 表里 slot -> #f 表示该 interval 走帧槽。
(define current-instr-homes (make-parameter #f))

(define (slot-global-home s)
  (define regs (current-slot-regs))
  (and regs (hash-ref regs s #f)))

(define (slot-home-in homes s)
  (if homes
      (hash-ref homes s #f)
      (slot-global-home s)))

(define (slot-home s)
  (slot-home-in (current-instr-homes) s))

(define (load-mnemonic t)
  (cond
    [(type-bool? t) 'lbu]
    [(int-type? t)
     (case (bnum-width t)
       [(8)  (if (bnum-signed? t) 'lb  'lbu)]
       [(16) (if (bnum-signed? t) 'lh  'lhu)]
       [(32) (if (bnum-signed? t) 'lw  'lwu)]
       [(64) 'ld]
       [else (errorf "bad integer width in ~a" (type->string t))])]
    [(or (type-ptr? t) (type-lambda-ptr? t) (type-value? t)) 'ld]
    [else (errorf "cannot load aggregate/unsupported type by value: ~a" (type->string t))]))

(define (store-mnemonic t)
  (cond
    [(type-bool? t) 'sb]
    [(int-type? t)
     (case (bnum-width t)
       [(8) 'sb]
       [(16) 'sh]
       [(32) 'sw]
       [(64) 'sd]
       [else (errorf "bad integer width in ~a" (type->string t))])]
    [(or (type-ptr? t) (type-lambda-ptr? t) (type-value? t)) 'sd]
    [else (errorf "cannot store aggregate/unsupported type by value: ~a" (type->string t))]))

;; 把寄存器里的值按 t 规范化到 64 位规范值。
;; 用于 home 寄存器写回，以及 bool 从外部内存 load 后的收口。
(define (normalize-reg r t)
  (cond
    [(type-bool? t) (list (list 'andi r r 1))]
    [(and (int-type? t) (< (bnum-width t) 64))
     (define w (bnum-width t))
     (define sh (- 64 w))
     (list (list 'slli r r sh)
           (list (if (bnum-signed? t) 'srai 'srli) r r sh))]
    [else '()]))

(define (slot-load-mem-at r base s)
  (define m (load-mnemonic (slot-type s)))
  (define off (slot-off s))
  (define insns
    (cond
      [(fits12? off) (list (list m r base off))]
      [(eq? r base)
       ;; 大偏移且 r 同时是 base：先把地址算到 t6，再加载。
       (append (li-or-addi 't6 off)
               (list (list 'add r base 't6)
                     (list m r r 0)))]
      [else (append (plus r base off) (list (list m r r 0)))]))
  (if (type-bool? (slot-type s))
      (append insns (normalize-reg r (slot-type s)))
      insns))

(define (slot-store-mem-at base s r)          ; r 不得是 t6（大偏移内存路径）
  (when (eq? r 't6)
    (errorf "slot-store: value register t6 conflicts with address scratch"))
  (define m (store-mnemonic (slot-type s)))
  (define off (slot-off s))
  (cond
    [(fits12? off) (list (list m off base r))]
    [else (append (plus 't6 base off) (list (list m 0 't6 r)))]))

(define (slot-load-mem r s) (slot-load-mem-at r 's11 s))
(define (slot-store-mem s r) (slot-store-mem-at 's11 s r))

(define (slot-load r s)
  (define p (slot-home s))
  (cond
    [(and p (eq? p r)) '()]
    [p (list (list 'addi r p 0))]
    [else (slot-load-mem r s)]))

(define (slot-store s r)
  (define p (slot-home s))
  (cond
    [p
     ;; home 永远保存规范化后的 64 位值。
     (append (if (eq? p r) '() (list (list 'addi p r 0)))
             (normalize-reg p (slot-type s)))]
    [else (slot-store-mem s r)]))

;; 调用者写 callee 参数槽：base 是目标帧基址，s 是 callee 的参数 slot。
(define (slot-load-at r base s) (slot-load-mem-at r base s))
(define (slot-store-at base s r) (slot-store-mem-at base s r))

;; 目标地址已经在寄存器 addr 里时使用。
(define (load-scalar-at r addr t)
  (define insns (list (list (load-mnemonic t) r addr 0)))
  (if (type-bool? t) (append insns (normalize-reg r t)) insns))

(define (store-scalar-at addr t r)
  (list (list (store-mnemonic t) 0 addr r)))

;; ---------------------------------------------------------------------------
;; collect：BIR -> sections（无地址）

(define (code-module c) (drop-right (bir-code-label c) 1))
(define (global-module g) (drop-right (bir-global-label g) 1))

(define (collect-sections m params [has-image? #t] [image #f]
                          #:extra-sections [extra '()]
                          #:extra-modules [extra-modules '()]
                          #:rt-entry [rt-entry-key #f])
  (define codes (bir-module-codes m))
  (define globals (bir-module-globals m))
  (define rt-entry-code
    (and rt-entry-key
         (findf (lambda (c) (eq? (bir-code-sym c) rt-entry-key)) codes)))
  (unless rt-entry-code
    (errorf "static boot needs a bind-rt-entry target in BIR"))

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
  (define by-global
    (for/hash ([g (in-list globals)])
      (values (bir-global-label g) (bir-global-type g))))
  (define desc-of (make-hash))
  (for ([c (in-list codes)])
    (hash-set! desc-of (bir-code-sym c) (append (bir-code-label c) '(desc))))

  (define sections
    (append
     (append* (for/list ([p (in-list module-order)])
                (module-sections p
                                 (reverse (hash-ref codes-by-module p '()))
                                 (reverse (hash-ref globals-by-module p '()))
                                 by-global by-sym desc-of has-image? image)))
     extra
     (list (make-boot-data params rt-entry-code))))
  ;; asm 等额外 module 也参与 layout 的默认 placement 顺序。
  (define full-order
    (append module-order
            (for/list ([p (in-list extra-modules)]
                       #:unless (member (path-list p) module-order))
              (path-list p))))
  (values sections (cons '(d boot) full-order)))

;; ---- 每类 section 的构造（保持扁平，避免深嵌套）

;; 把 section 头加在第一个 code block 的 label 列表上。
(define (add-section-head head blocks)
  (match blocks
    [(cons (cons 'block (cons labels instrs)) rest)
     (cons (cons 'block (cons (cons head labels) instrs)) rest)]
    [_ (errorf "section has no code block for head ~a" head)]))

(define (make-data-b-section key head items)
  (b-section key '() items (cons head (data-item-labels items)) '()))

;; boot：段头和首帧是静态 data，asm 只负责把地址装进 s7-s11。
(define (make-boot-data params rt-entry-code)
  (define head '(d boot data))
  (define arena-size (image-params-arena-size params))
  (define heap-size (image-params-heap-size params))
  (define entry-layout (bir-code-layout rt-entry-code))
  (define frame-size (frame-layout-size entry-layout))
  (unless (<= (+ 64 frame-size) arena-size)
    (errorf "static boot frame (~a) does not fit in arena (~a)" (+ 64 frame-size) arena-size))
  (define items
    (list
     (cons 'label head)

     (cons 'label '(d arena)) (list 'align 16)
     ;; 64-byte segment header
     (list 'value 8 0)              ; link
     (list 'value 8 0)              ; owner
     (list 'value 8 arena-size)     ; limit
     (list 'value 8 frame-size)     ; used
     (list 'value 8 1)              ; flags: bottom
     (list 'value 8 0)              ; ur.ret-addr
     (list 'value 8 0)              ; ur.parent-sfp
     (list 'value 8 0)              ; reserved
     ;; first frame at arena+64
     (list 'value 8 '(rt underflow))
     (list 'value 8 (append (bir-code-label rt-entry-code) '(layout)))
     (list 'value 8 0)
     (list 'fill (- arena-size 64 frame-size) 0)
     (cons 'label '(d arena-end))

     (cons 'label '(d heap)) (list 'align 16)
     (list 'fill heap-size 0)
     (cons 'label '(d heap-end))
     (list 'align 1)))
  (make-data-b-section (list '(d boot) 'data) head items))

(define (module-sections p codes globals by-global by-sym desc-of has-image? image)
  (filter values
          (list (make-text-section p codes by-global by-sym desc-of has-image? image)
                (make-rodata-section p codes desc-of)
                (make-data-section p globals)
                (make-bss-section p globals))))

(define (make-text-section p codes by-global by-sym desc-of has-image? image)
  (and (pair? codes)
       (let* ([head (append p '(text))]
              [parts (for/list ([c (in-list codes)])
                       (define-values (ins marks)
                         (emit-bir-code c by-global by-sym desc-of image has-image?))
                       (cons (segments->blocks (bir-code-label c) ins) marks))]
              [blocks (add-section-head head (append* (map car parts)))]
              [marks (append* (map cdr parts))])
         (b-section (list p 'text) blocks '() (list head) marks))))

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
         (list 'value 8 (frame-layout-align l))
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

;; 全局槽按声明类型放置；data 初值按存储宽度编码。
(define (global-type g) (bir-global-type g))
(define (global-align g) (max 1 (type-align (global-type g))))
(define (global-size g) (max 1 (type-size (global-type g))))
(define (global-value-width g)
  (define n (type-size (global-type g)))
  (if (memq n '(1 2 4 8)) n 8))

(define (mask-init-value n width)
  (case width
    [(1) (bitwise-and n #xFF)]
    [(2) (bitwise-and n #xFFFF)]
    [(4) (bitwise-and n #xFFFFFFFF)]
    [else n]))

(define (global-init-value g)
  (define init (bir-global-init g))
  (cond
    [(exact-integer? init) (mask-init-value init (global-value-width g))]
    [else init]))

(define (make-data-section p globals)
  (define gs (filter (lambda (g) (bir-global-init g)) globals))
  (and (pair? gs)
       (let* ([head (append p '(data))]
              [items (append (list (cons 'label head))
                             (append* (for/list ([g (in-list gs)])
                                        (list (list 'align (global-align g))
                                              (cons 'label (bir-global-label g))
                                              (list 'value (global-value-width g)
                                                    (global-init-value g))))))])
         (make-data-b-section (list p 'data) head items))))

(define (make-bss-section p globals)
  (define gs (filter (lambda (g) (not (bir-global-init g))) globals))
  (and (pair? gs)
       (let* ([head (append p '(bss))]
              [items (append (list (cons 'label head))
                             (append* (for/list ([g (in-list gs)])
                                        (list (list 'align (global-align g))
                                              (cons 'label (bir-global-label g))
                                              (list 'reserve (global-size g))))))])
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
  (define (place-labels segname labels)
    (and (pair? labels) (cons 'place (cons segname labels))))
  (define spec
    `((origin #x10000000)
      (segments
       (segment (name text) (kind code) (start #x10000000) (end #x14000000) (align 16))
       (segment (name data) (kind data) (start #x20000000) (end #x24000000) (align 16))
       (segment (name bss) (kind hole) (start #x30000000) (size #x4000000) (align 16)))
      ,@(filter values
                (list
                 (place-labels 'text (text-heads sections))
                 (place-labels 'data
                               (append* (for/list ([s (in-list sections)]
                                                   #:when (memq (cadr (b-section-key s)) '(rodata data)))
                                          (b-section-labels s))))
                 (place-labels 'bss
                               (append* (for/list ([s (in-list sections)]
                                                   #:when (eq? (cadr (b-section-key s)) 'bss))
                                          (b-section-labels s))))))))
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

(define (build-program m params image sections extra-sections rt-entry)
  (define secs
    (cond
      [sections (append sections extra-sections)]
      [else (let-values ([(collected _order)
                         (collect-sections m params (and image #t) image
                                           #:extra-sections extra-sections
                                           #:rt-entry rt-entry)])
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

(define (emit-image m [params (default-image-params)] #:image [image #f]
                    #:sections [sections #f]
                    #:extra-sections [extra-sections '()]
                    #:entry-chain [entry-chain #f]
                    #:rt-entry [rt-entry #f])
  (unless entry-chain
    (errorf "emit-image needs layout entry label chain"))
  (define build (build-program m params image sections extra-sections rt-entry))
  (values (build->flat-image build)
          (link-symbol-address build entry-chain)
          build))

;; layout (entry …) 的地址来自最终 link 表；没有 layout entry 时沿用 text 基址。
(define (link-symbol-address build chain)
  (define link (findf (lambda (x) (and (pair? x) (eq? (car x) 'link))) (cdr build)))
  (unless link (errorf "entry: build has no link table"))
  (define hit
    (findf (lambda (e)
             (and (pair? e) (eq? (car e) 'symbol) (equal? (cadr e) chain)))
           (cdr link)))
  (unless hit (errorf "layout entry label not found: ~a" chain))
  (caddr hit))

(define (emit-program m [params (default-image-params)] #:image [image #f]
                      #:sections [sections #f]
                      #:extra-sections [extra-sections '()]
                      #:rt-entry [rt-entry #f])
  (build-program m params image sections extra-sections rt-entry))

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


;; native 指令列表里可能夹着 i-label（例如调用点 label）。label 占 0 字节。
(define (native-insns-size insns)
  (for/sum ([i (in-list insns)] #:unless (i-label? i))
    (instruction-size i #:word-size 'rv64)))

;; ---------------------------------------------------------------------------
;; 一个 BIR code

(define (global-type-of label by-global)
  (or (hash-ref by-global label #f)
      (errorf "unknown global type for label ~a" label)))

(define (emit-bir-code c by-global by-sym desc-of image has-image?)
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
    ;; 参数槽只在入口处 home 仍生效时从帧槽装入。
    (define entry-homes
      (let ([instr-homes (bir-code-instr-homes c)])
        (and instr-homes
             (let* ([b (and (pair? (bir-code-blocks c)) (car (bir-code-blocks c)))]
                    [is (and b (bir-block-instrs b))]
                    [t (and b (bir-block-term b))])
               (or (and (pair? is) (hash-ref instr-homes (car is) #f))
                   (and t (hash-ref instr-homes t #f)))))))
    (define param-prologue
      (append*
       (for/list ([off (in-list (frame-layout-param-slots layout))])
         (define s (findf (lambda (sl) (= (slot-off sl) off)) all-slots))
         (define p (and s (slot-home-in entry-homes s)))
         (if p (slot-load-mem p s) '()))))
    (define prologue (append val-prologue param-prologue))
    (define offset
      (if (null? prologue)
          0
          (native-insns-size prologue)))
    (define body-rev '())
    (define marks-rev '())
    ;; prologue 没有对应的 BIR 指令，但要有地址 -> 函数的归因。
    (set! marks-rev
          (cons (list (bir-code-label c) #f -1 0
                      (synthetic-source (bir-code-src c))
                      '())
                marks-rev))
    (for ([i (in-list (bir-code-instrs c))] [ordinal (in-naturals)])
      (define-values (ins lines)
        (parameterize ([current-instr-homes (bir-code-home-map-at c i)])
          (if (i-asm? i)
              (emit-asm-lines i)
              (let ([ins (emit-bir i size by-global by-sym desc-of label-chain image has-image?)])
                (values ins
                        (native-lines
                         (for/list ([x (in-list ins)])
                           (cons x (i-src i)))))))))
      (set! body-rev (append body-rev ins))
      (define src (i-src i))
      (set! marks-rev
            (cons (list (bir-code-label c) i ordinal offset src lines)
                  marks-rev))
      (set! offset (+ offset (native-insns-size ins))))
    (values (append prologue body-rev)
            (reverse marks-rev))))

;; li 的字节数随值变化；补 nop 到固定 16B，保证 measure 与 encode 尺寸一致（E2/E8）
(define (emit-address-const value)
  (define insn (list 'li 't0 value))
  (define n (instruction-size insn #:word-size 'rv64))
  (define target (cond [(<= n 16) 16] [(<= n 40) 40] [else (errorf "address constant too wide: ~x" value)]))
  (append (list insn) (make-list (quotient (- target n) 4) '(nop))))

(define (emit-bir i size by-global by-sym desc-of label-chain image has-image?)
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
     (define t (global-type-of (i-global-get-label i) by-global))
     (append (list (list 'la-pcrel 't0 (i-global-get-label i)))
             (load-scalar-at 't0 't0 t)
             (slot-store (i-global-get-dst i) 't0))]
    [(i-global-set? i)
     (define t (global-type-of (i-global-set-label i) by-global))
     (append (slot-load 't1 (i-global-set-src i))
             (list (list 'la-pcrel 't0 (i-global-set-label i)))
             (store-scalar-at 't0 t 't1))]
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
     (define p (slot-global-home s))
     (if p (slot-store-mem s p) '())]
    [(i-reload? i)
     (define s (i-reload-slot i))
     (define p (slot-global-home s))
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
   (if (type-bool? t) (normalize-reg 't1 t) '())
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
              (store-scalar-at 't2 (slot-type p) 't1))))
   (list (list 'addi 's11 't0 0))
   (list (list 'jump-auipc-jalr 'x0 't3 (bir-code-label callee)))
   (list (i-label ret-id (synthetic-source (i-src i))))
   (if (i-call-dst i) (slot-store (i-call-dst i) 'a0) '())))


;; native 指令序列 -> native-line。label 占 0 字节，不进入 lines。
;; pairs : (listof (cons native-instr source))
(define (native-lines pairs)
  (let loop ([ps pairs] [rel 0] [out '()])
    (cond
      [(null? ps) (reverse out)]
      [else
       (define p (car ps))
       (define x (car p))
       (define src (cdr p))
       (cond
         [(i-label? x) (loop (cdr ps) rel out)]
         [else
          (loop (cdr ps)
                (+ rel (instruction-size x #:word-size 'rv64))
                (cons (native-line rel x src) out))])])))

;; i-asm 的 native 指令 + 逐条 source。
;; region 边界 load/store 由 emitter 生成，继承 asm 表达式的 src；
;; raw 指令展开出的每条 native 继承该 raw 指令的 src。
(define (emit-asm-lines i)
  (define region-src (i-asm-src i))
  (define (with-src ins src)
    (for/list ([x (in-list ins)]) (cons x src)))
  (define pre
    (append*
     (for/list ([b (in-list (i-asm-bind i))] #:when (memq (cadr b) '(in inout)))
       (define preg (car b))
       (define slot (caddr b))
       (if slot (with-src (slot-load preg slot) region-src) '()))))
  (define body
    (append*
     (for/list ([ai (in-list (i-asm-instrs i))])
       (define datum (asm-instr-datum ai))
       (if (and (pair? datum) (eq? (car datum) 'fixed-reg))
           '()
           (with-src (list datum) (asm-instr-src ai))))))
  (define post
    (append*
     (for/list ([b (in-list (i-asm-bind i))] #:when (memq (cadr b) '(out inout)))
       (define preg (car b))
       (define slot (caddr b))
       (if slot (with-src (slot-store slot preg) region-src) '()))))
  (define lines (native-lines (append pre body post)))
  (values (map native-line-datum lines) lines))

(define (emit-asm i)
  (define-values (ins _lines) (emit-asm-lines i))
  ins)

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
              (store-scalar-at 't2 (slot-type p) 't1))))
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

(define (lambda-ptr-param-types s)
  (define t (slot-type s))
  (unless (type-lambda-ptr? t)
    (errorf "indirect call target is not lambda-ptr: ~a" (type->string t)))
  (lambda-ptr-params t))

(define (emit-call-ptr i size label-chain)
  (define ret-chain (label-chain (i-call-ptr-ret-id i)))
  (define ptys (lambda-ptr-param-types (i-call-ptr-target i)))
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
               [pty (in-list ptys)]
               [idx (in-naturals)])
      (append (slot-load 't1 r)
              (layout-param-offset-insns 't2 't5 idx)
              (list (list 'add 't2 't0 't2))
              (store-scalar-at 't2 pty 't1))))
   (list (list 'addi 's11 't0 0)
         (list 'ld 't3 't4 0)
         (list 'jalr 'x0 't3 0)
         (i-label (i-call-ptr-ret-id i) (synthetic-source (i-src i))))
   (if (i-call-ptr-dst i) (slot-store (i-call-ptr-dst i) 'a0) '())))

(define (emit-tailcall-ptr i size label-chain)
  (define fallback-chain (label-chain (i-tailcall-ptr-fallback-id i)))
  (define ret-chain (label-chain (i-tailcall-ptr-ret-id i)))
  (define ptys (lambda-ptr-param-types (i-tailcall-ptr-target i)))
  (define (copy-args base)
    (append*
     (for/list ([r (in-list (i-tailcall-ptr-rands i))]
                [pty (in-list ptys)]
                [idx (in-naturals)])
       (append (slot-load 't1 r)
               (layout-param-offset-insns 't2 't5 idx)
               (list (list 'add 't2 base 't2))
               (store-scalar-at 't2 pty 't1)))))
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
   (list (i-label (i-tailcall-ptr-fallback-id i) (synthetic-source (i-src i))))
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
         (i-label (i-tailcall-ptr-ret-id i) (synthetic-source (i-src i)))
         (list 'ld 't1 's11 0)
         (list 'ld 't2 's11 16)
         (list 'add 's11 's7 't2)
         (list 'jalr 'x0 't1 0))))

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
     (define bss-bytes (max (+ (bytes-of 'bss)
                               (image-params-arena-size params)
                               (image-params-heap-size params))
                            16))
     (define (place-labels segname labels)
       (and (pair? labels) (cons 'place (cons segname labels))))
     `((origin ,code-base)
       (segments
        (segment (name text) (kind code) (start ,code-base) (end ,text-end) (align 16))
        (segment (name data) (kind data) (start ,data-base) (end ,data-end) (align 16))
        (segment (name bss) (kind hole) (start ,bss-base) (size ,bss-bytes) (align 16)))
       ,@(filter values
                 (list
                  (place-labels 'text (text-heads sections))
                  (place-labels 'data
                                (append* (for/list ([s (in-list sections)]
                                                    #:when (memq (cadr (b-section-key s)) '(rodata data)))
                                           (b-section-labels s))))
                  (place-labels 'bss
                                (append* (for/list ([s (in-list sections)]
                                                    #:when (eq? (cadr (b-section-key s)) 'bss))
                                           (b-section-labels s)))))))]))

(define (section->region-name s image)
  (define sec (layout-section image (path-list (car (b-section-key s))) (cadr (b-section-key s))))
  (unless sec
    (errorf "layout has no section for ~a" (b-section-key s)))
  (section-region sec))


;; ---------------------------------------------------------------------------
;; 位置 -> 地址映射

(struct code-position (code instr pos address section-offset image-offset src)
  #:transparent)

(define (build-segments build)
  (filter (lambda (x) (and (pair? x) (eq? (car x) 'segment))) (cdr build)))

(define (build-image-base build)
  (define segs
    (filter (lambda (s) (bytes? (cadr (assq 'bytes (cdr s)))))
            (build-segments build)))
  (unless (pair? segs) (errorf "image has no bytes to emit"))
  (apply min (map (lambda (s) (cadr (assq 'start (cdr s)))) segs)))

;; 每个文本 section 的 mark 是
;; (code-label bir-instr ordinal code-relative-offset src native-lines)。
;; 这里把 code-relative offset 变成绝对地址 / section offset / flat image offset。
(define (code-offset-map build sections)
  (define base (build-image-base build))
  (define out (make-hash))
  (for ([s (in-list sections)]
        #:when (eq? (cadr (b-section-key s)) 'text))
    (define section-addr
      (link-symbol-address build (car (b-section-labels s))))
    (for ([m (in-list (b-section-marks s))])
      (match-define (list code instr ordinal rel src _lines) m)
      (define code-addr (link-symbol-address build code))
      (define addr (+ code-addr rel))
      (define pos
        (code-position code instr ordinal addr
                       (- addr section-addr)
                       (- addr base)
                       src))
      ;; 兼容旧 key：只有真实 BIR 指令（prologue mark 的 instr = #f）。
      (when instr (hash-set! out (list code instr) pos))))
  out)

;; 全部位置，按 section 顺序 + 指令顺序（确定性；SRC8）。
(define (code-positions build sections)
  (append*
   (for/list ([s (in-list sections)]
              #:when (eq? (cadr (b-section-key s)) 'text))
     (define section-addr
       (link-symbol-address build (car (b-section-labels s))))
     (for/list ([m (in-list (b-section-marks s))])
       (match-define (list code instr ordinal rel src _lines) m)
       (define code-addr (link-symbol-address build code))
       (define addr (+ code-addr rel))
       (code-position code instr ordinal addr
                      (- addr section-addr)
                      (- addr (build-image-base build))
                      src)))))

;; source -> (listof code-position)，按地址顺序。
;; 这是 1:N 的反向视图；由有序 positions 分组派生，不依赖 hash 遍历。
(define (positions-by-source positions)
  (define out (make-hash))
  (for ([p (in-list positions)])
    (hash-update! out (code-position-src p)
                  (lambda (xs) (cons p xs)) '()))
  (for/hash ([(src ps) (in-hash out)])
    (values src (reverse ps))))

;; 最终 native 指令级 listing（每条 native 指令对应一个 source）。
;; 元素：(code instr ordinal address section-offset image-offset native-datum native-rel src)
(define (asm-listing build sections)
  (append*
   (for/list ([s (in-list sections)]
              #:when (eq? (cadr (b-section-key s)) 'text))
     (define section-addr
       (link-symbol-address build (car (b-section-labels s))))
     (append*
      (for/list ([m (in-list (b-section-marks s))])
        (match-define (list code instr ordinal rel src lines) m)
        (define code-addr (link-symbol-address build code))
        (for/list ([line (in-list lines)])
          (define nrel (native-line-rel line))
          (define datum (native-line-datum line))
          (define lsrc (native-line-src line))
          (define addr (+ code-addr rel nrel))
          (list code instr ordinal addr
                (- addr section-addr)
                (- addr (build-image-base build))
                datum nrel lsrc)))))))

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
