#lang racket/base

;; backend/sections：machine-module -> section（无地址）+ measure。
;;
;; section 是 collect/measure 的纯数据；地址由 layout link 决定。
;; 度量先于 link，编码晚于 link（E8）。measure 与 emit 使用同一份 section 内容。

(provide (struct-out image-params)
         default-image-params
         (struct-out b-section)
         collect-sections
         measure-sections
         code-form
         text-heads
         module->key
         path-list)

(require racket/list
         racket/match
         (file "/home/lu96/work/racket-s-compiler/riscv/riscv-compiler/api.rkt")
         "../common/api.rkt"
         "../types/api.rkt"
         "../core/api.rkt"
         "../layout/api.rkt"
         "emit.rkt")

(define (errorf fmt . args) (apply error 'backend-sections fmt args))

(struct image-params (code-base data-base bss-base arena-size heap-size target) #:transparent)
;; arena-size / heap-size 是静态 boot data 里的 arena/heap 容量。

(define (default-image-params)
  (image-params #x80000000    ; text
                #x80008000    ; rodata + data
                #x8000C000    ; bss（含 arena/heap）
                #x4000        ; 16 KiB arena
                #x4000        ; 16 KiB heap
                target-rv64-all))

;; key = (list module-path kind)；kind ∈ text | rodata | data | bss
;; blocks : text section 的 riscv-compiler block；items : 其它 section 的 data item
;; labels : 该 section 的所有 label chain（place 用；第一个是 section 头）
(struct b-section (key blocks items labels marks) #:transparent)

(define (module->key path kind) (list path kind))

(define (path-list p) (if (symbol? p) (list p) p))

;; ---------------------------------------------------------------------------
;; collect：machine-module -> sections（无地址）

(define (code-module c) (drop-right (bir-code-label c) 1))
(define (global-module g) (drop-right (bir-global-label g) 1))

(define (collect-sections m params [has-image? #t] [image #f]
                          #:extra-sections [extra '()]
                          #:extra-modules [extra-modules '()]
                          #:rt-entry [rt-entry-key #f])
  (define machine-codes (machine-module-codes m))
  (define codes (for/list ([mc (in-list machine-codes)]) (machine-code-code mc)))
  (define globals (machine-module-globals m))
  (define rt-entry-code
    (and rt-entry-key
         (findf (lambda (c) (eq? (bir-code-sym c) rt-entry-key)) codes)))
  (unless rt-entry-code
    (errorf "static boot needs a bind-rt-entry target in BIR"))

  ;; 模块顺序：先 code，再只有全局槽的模块；去重并保持首次出现序。
  (define module-order
    (let ([seen (make-hash)] [out '()])
      (for ([p (in-list (append (map (lambda (mc) (code-module (machine-code-code mc)))
                                      machine-codes)
                                (map global-module globals)))])
        (unless (hash-has-key? seen p)
          (hash-set! seen p #t)
          (set! out (cons p out))))
      (reverse out)))

  (define codes-by-module
    (for/fold ([h (make-hash)]) ([mc (in-list machine-codes)])
      (hash-update! h (code-module (machine-code-code mc))
                    (lambda (xs) (cons mc xs)) '())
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

(define (module-sections p machine-codes globals by-global by-sym desc-of has-image? image)
  (define codes (for/list ([mc (in-list machine-codes)]) (machine-code-code mc)))
  (filter values
          (list (make-text-section p machine-codes by-global by-sym desc-of has-image? image)
                (make-rodata-section p codes desc-of)
                (make-data-section p globals image has-image?)
                (make-bss-section p globals))))

(define (make-text-section p machine-codes by-global by-sym desc-of has-image? image)
  (and (pair? machine-codes)
       (let* ([head (append p '(text))]
              [parts (for/list ([mc (in-list machine-codes)])
                       (define c (machine-code-code mc))
                       (define-values (ins marks)
                         (emit-bir-code mc by-global by-sym desc-of image has-image?))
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

(define (layout-const-int image has-image? sym kind)
  (define s (and image (lookup-symbol image sym)))
  (when (and image (not s))
    (errorf "global initializer: layout symbol not found: ~a" sym))
  (and s
       (case kind
         [(addr) (layout-symbol-addr s)]
         [(end) (layout-symbol-end s)]
         [(size) (layout-symbol-size s)]
         [(align) (layout-symbol-align s)]
         [else (errorf "global initializer: bad layout kind: ~a" kind)])))

(define (global-init-value g image has-image?)
  (define init (bir-global-init g))
  (cond
    [(exact-integer? init) (mask-init-value init (global-value-width g))]
    [(and (pair? init) (eq? (car init) 'layout))
     (or (layout-const-int image has-image? (cadr init) (caddr init)) 0)]
    [else init]))

(define (make-data-section p globals image has-image?)
  (define gs (filter (lambda (g) (bir-global-init g)) globals))
  (and (pair? gs)
       (let* ([head (append p '(data))]
              [items (append (list (cons 'label head))
                             (append* (for/list ([g (in-list gs)])
                                        (list (list 'align (global-align g))
                                              (cons 'label (bir-global-label g))
                                              (list 'value (global-value-width g)
                                                    (global-init-value g image has-image?))))))])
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

