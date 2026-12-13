#lang racket/base

;; 槽与帧布局（03 §1、08 §4）
;;
;; 存储布局按类型真实宽度：
;;   raw 区 = 标量/ptr/聚合按各自 align/size 依次放置
;;   value 区 = 8 字节 tagged word，放在 raw 区之后
;;
;; BIR 层的“值宽度”仍是 64 位；由 backend 的 slot-load/store 负责
;; “load 扩展、store 截断”。slot 自己携带 type，是宽度的唯一真相。

(provide (struct-out slot)
         (struct-out frame-layout)
         empty-frame-layout
         make-builder
         layout-add-slot!
         layout-add-param!
         layout-add-temp!
         layout-free-temp!
         layout-finish!
         layout-slot
         frame-layout-add-raw-slots
         frame-layout-repack)

(require racket/list
         "../types/api.rkt")

(struct slot
  (region      ; 'raw | 'value
   type        ; type struct
   key         ; key | #f（temp）
   temp?
   name
   off
   size
   align)
  #:mutable)

(struct frame-layout (size align ptr-base ptr-n raw-base raw-n val-base val-n
                      n-param param-slots flags slot-map slots)
  #:transparent)
;; slots    : 全部槽（raw 按偏移，value 按偏移）；临时槽也在里面
;; slot-map : key -> slot，只含带 key 的局部/参数；临时槽没有 key，不进这张表

(define frame-align 16)

(define (empty-frame-layout)
  (frame-layout 32 frame-align 24 0 24 0 24 0 0 '() 0 (hash) '()))

(struct layout-builder (raw-cursor val-slots raw-slots params) #:mutable)

(define (make-builder) (layout-builder 24 '() '() '()))

(define (layout-add-slot! b key t name temp?)
  (cond
    [(type-value? t)
     ;; value 区：tagged word；布局供运行时 GC 使用，rt 编译器不扫描
     (define s (slot 'value t key temp? name #f 8 8))
     (set-layout-builder-val-slots! b (append (layout-builder-val-slots b) (list s)))
     s]
    [else
     ;; raw 区：标量/ptr/lambda-ptr/聚合都按真实 size/align
     (define align (max 1 (type-align t)))
     (define cur (align-up (layout-builder-raw-cursor b) align))
     (define s (slot 'raw t key temp? name cur (type-size t) align))
     (set-layout-builder-raw-cursor! b (+ cur (type-size t)))
     (set-layout-builder-raw-slots! b (append (layout-builder-raw-slots b) (list s)))
     s]))

(define (layout-add-param! b key t name)
  (define s (layout-add-slot! b key t name #f))
  (set-layout-builder-params! b (append (layout-builder-params b) (list s)))
  s)

(define (layout-add-temp! b t name)
  (layout-add-slot! b #f t name #t))

(define (layout-free-temp! b s) (void))       ; v1 不复用（T5 §3）

(define (layout-finish! b)
  (define raw-size (- (layout-builder-raw-cursor b) 24))
  (define val-base (align-up (+ 24 raw-size) 8))
  (define val-n (length (layout-builder-val-slots b)))
  (for ([s (in-list (layout-builder-val-slots b))] [i (in-naturals)])
    (set-slot-off! s (+ val-base (* 8 i))))
  (define raw-slots (layout-builder-raw-slots b))
  (define val-slots (layout-builder-val-slots b))
  (define params (layout-builder-params b))
  (define all (append raw-slots val-slots))
  (define smap (for/hash ([s (in-list all)] #:when (slot-key s))
                 (values (slot-key s) s)))
  ;; raw-n 只用于 layout 描述符的兼容字段：按 8 字节单元向上取整。
  ;; raw 区不参与 GC 扫描；精确宽度由 slot-map / slot-off 表示。
  (define raw-n (quotient (+ raw-size 7) 8))
  (define frame-size (align-up (+ val-base (* 8 val-n)) frame-align))
  (frame-layout frame-size frame-align 24 0 24 raw-n
                val-base val-n (length params) (map slot-off params) 0 smap all))

(define (layout-slot l k) (hash-ref (frame-layout-slot-map l) k #f))

;; 压缩帧：只保留 keep 里的槽，按 region/align 紧密重排，其余槽从 layout 里删除。
;;
;; 约束：
;;   - param 槽必须保持原偏移（caller 用立即数偏移写它们）。这里要求 param 槽
;;     恰好构成从 24 开始的紧密 raw 前缀（lower 就是这么放的），否则原样返回；
;;   - 槽对象身份不变，只改 `slot-off`，所以指令里的 `m-frame` 引用自动跟随；
;;   - value 区排在 raw 区之后，`val-base`/`val-n` 重新计算。
;; 调用时机：spill 物化 + prologue 之后、emit/sections 之前——此时“哪些槽还被
;; 引用”才是最终答案（RA 之后大部分 BIR 槽都不再被引用）。
(define (frame-layout-repack l keep params)
  (define keep* (remove-duplicates (append params keep) eq?))
  (define (raw? s) (eq? (slot-region s) 'raw))
  (define (dense-prefix? slots)
    ;; 从 24 开始按 align 递增，检查 offsets 是否正好吻合 builder 的排版。
    (let loop ([ss (sort slots < #:key slot-off)] [cursor 24])
      (cond
        [(null? ss) #t]
        [else
         (define s (car ss))
         (define want (align-up cursor (max 1 (slot-align s))))
         (and (= (slot-off s) want)
              (loop (cdr ss) (+ want (slot-size s))))])))
  (define raw-params (sort (filter raw? params) < #:key slot-off))
  (define (survives? s) (and (memq s keep*) #t))
  (cond
    [(or (not (dense-prefix? raw-params))
         (not (= (length raw-params) (length params)))
         (not (andmap survives? params)))
     l]
    [else
     (define pinned-end
       (for/fold ([end 24]) ([s (in-list raw-params)])
         (max end (+ (slot-off s) (slot-size s)))))
     (define rest-raw
       (sort (for/list ([s (in-list (frame-layout-slots l))]
                        #:when (and (raw? s) (survives? s)
                                    (not (memq s raw-params))))
               s)
             < #:key slot-off))
     (define raw-end
       (for/fold ([cursor pinned-end]) ([s (in-list rest-raw)])
         (define off (align-up cursor (max 1 (slot-align s))))
         (set-slot-off! s off)
         (+ off (slot-size s))))
     (define val-base (align-up raw-end 8))
     (define val-slots
       (sort (for/list ([s (in-list (frame-layout-slots l))]
                        #:when (and (eq? (slot-region s) 'value) (survives? s)))
               s)
             < #:key slot-off))
     (for ([s (in-list val-slots)] [i (in-naturals)])
       (set-slot-off! s (+ val-base (* 8 i))))
     (define raw-size (- raw-end 24))
     (define slots* (append raw-params rest-raw val-slots))
     (struct-copy frame-layout l
                  [size (align-up (+ val-base (* 8 (length val-slots))) frame-align)]
                  [raw-base 24]
                  [raw-n (quotient (+ (max 0 raw-size) 7) 8)]
                  [val-base val-base]
                  [val-n (length val-slots)]
                  [param-slots (map slot-off params)]
                  [slot-map (for/hash ([s (in-list slots*)] #:when (slot-key s))
                              (values (slot-key s) s))]
                  [slots slots*])]))

;; 在 raw 区尾部、value 区之前插入 n 个 8 字节 spill 槽。
;; 现有 raw 槽偏移不变；value 槽整体后移，槽对象本身被更新，BIR 引用仍然有效。
;; 返回 (values new-layout new-slots)。只应在后端 emit 之前调用（regalloc 阶段）。
(define (frame-layout-add-raw-slots l n)
  (cond
    [(zero? n) (values l '())]
    [else
     (define old-val-base (frame-layout-val-base l))
     (define new-val-base (+ old-val-base (* 8 n)))
     (define raw-slots
       (for/list ([s (in-list (frame-layout-slots l))]
                  #:when (eq? (slot-region s) 'raw))
         s))
     (define val-slots
       (for/list ([s (in-list (frame-layout-slots l))]
                  #:when (eq? (slot-region s) 'value))
         s))
     (define spill-type (int-type-by-name 's64))
     (define spill-slots
       (for/list ([i (in-range n)])
         (slot 'raw spill-type #f #t 'asm-spill
               (+ old-val-base (* 8 i)) 8 8)))
     (for ([s (in-list val-slots)] [i (in-naturals)])
       (set-slot-off! s (+ old-val-base (* 8 (+ n i)))))
     (define raw-size (- new-val-base 24))
     (define size
       (align-up (+ new-val-base (* 8 (frame-layout-val-n l))) frame-align))
     (values
      (struct-copy frame-layout l
                   [size size]
                   [raw-n (quotient (+ raw-size 7) 8)]
                   [val-base new-val-base]
                   [slots (append raw-slots spill-slots val-slots)])
      spill-slots)]))
