#lang racket/base

;; 槽与帧布局（03 §1、08 §4）
;;
;; raw 区 = 8 字节固定槽 ‖ 聚合对象（各自按 align 对齐）；value 区在 raw 之后。
;; 两个 profile 共用；差别只在"哪个 key 进哪个区"（R3 与 02 §2.2）。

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
         "type.rkt")

(struct slot (region off size key/type temp? name) #:mutable #:transparent)

(struct frame-layout (size align ptr-base ptr-n raw-base raw-n val-base val-n
                      n-param param-slots flags slot-map slots)
  #:transparent)
;; slots    : 全部槽（raw 按偏移，value 按偏移）；临时槽也在里面
;; slot-map : key -> slot，只含带 key 的局部/参数；临时槽没有 key，不进这张表

(define (empty-frame-layout)
  (frame-layout 24 8 24 0 24 0 24 0 0 '() 0 (hash) '()))

(struct layout-builder (raw-cursor val-slots raw-slots params) #:mutable)

(define (make-builder) (layout-builder 24 '() '() '()))

(define (layout-add-slot! b key/type t name temp?)
  (cond
    [(type-value? t)
     (define s (slot 'value #f 8 key/type temp? name))
     (set-layout-builder-val-slots! b (append (layout-builder-val-slots b) (list s)))
     s]
    [else
     (define align (max 1 (type-align t)))
     (define cur (align-up (layout-builder-raw-cursor b) align))
     (define s (slot 'raw cur (type-size t) key/type temp? name))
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
  (define smap (for/hash ([s (in-list all)] #:when (slot-key/type s))
                 (values (slot-key/type s) s)))
  (frame-layout (+ val-base (* 8 val-n)) 8 24 0 24 (quotient raw-size 8)
                val-base val-n (length params) (map slot-off params) 0 smap all))

(define (layout-slot l k) (hash-ref (frame-layout-slot-map l) k #f))
