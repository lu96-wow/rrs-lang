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
         layout-slot)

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
