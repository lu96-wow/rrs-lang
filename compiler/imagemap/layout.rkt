#lang racket/base

;; image-layout：布局结果的规范形式与纯数据往返（11 §3.5、§4.4、L12）
;;
;; 这里只放"链接之后的布局长什么样"：
;;   region   区间
;;   section  被 place 的 (module, kind)
;;   symbol   显式符号 + 自动符号（region / placement / symbol 各三四个）
;;   bind     layout-bind 的结果
;;
;; 纯数据形式（`image-layout->datum`）是跨阶段契约；struct 只用于进程内。

(provide
 (struct-out region)
 (struct-out section)
 (struct-out layout-symbol)
 (struct-out image-layout)
 (struct-out layout-binding)
 layout-region
 lookup-symbol
 layout-symbol-address
 layout-section
 empty-image-layout
 section-name
 auto-symbol-name?
 auto-symbol-names
 module-path-text
 image-layout->datum
 datum->image-layout
 image-layout=?)

(require racket/list
         racket/match
         racket/string
         "../common/api.rkt")

(struct region (name base end size align flags) #:transparent)
(struct section (module kind region base end size align) #:transparent)
(struct layout-symbol (name addr end size align kind flags) #:transparent)
(struct layout-binding (module-symbol symbol addr size align) #:transparent)

(struct image-layout
  (path regions region-order sections symbols symbol-order binds)
  #:transparent)
;; regions / symbols : hash name -> struct
;; region-order      : (listof name)，声明序
;; sections          : (listof section)，显式 place 声明序
;; symbol-order      : (listof name)，规范序（region autos → placement autos → 显式 → bind）
;; binds             : (listof layout-binding)，module 拓扑序 × layout-bind 源码序

;; ---------------------------------------------------------------------------
;; 查询

(define (empty-image-layout)
  (image-layout '() (make-hash) '() '() (make-hash) '() '()))

(define (layout-region l name) (hash-ref (image-layout-regions l) name #f))
(define (lookup-symbol l name) (hash-ref (image-layout-symbols l) name #f))
(define (layout-symbol-address l name)
  (define s (lookup-symbol l name))
  (and s (layout-symbol-addr s)))

(define (path-list p) (if (symbol? p) (list p) p))

(define (layout-section l module kind)
  (findf (lambda (s) (and (equal? (section-module s) (path-list module))
                          (eq? (section-kind s) kind)))
         (image-layout-sections l)))

;; 11 §3.5：段 (module, kind) 的自动符号 m/s
(define (module-path-text p)
  (cond
    [(symbol? p) (symbol->string p)]
    [(list? p) (string-join (map symbol->string p) "/")]
    [else (format "~a" p)]))

(define (section-name module kind)
  (string->symbol (format "~a/~a" (module-path-text module) kind)))

;; 自动符号集合（从 regions/sections 推导；不依赖 struct 里的额外字段）
(define (auto-symbol-names l)
  (define region-autos
    (append* (for/list ([name (in-list (image-layout-region-order l))])
               (define r (layout-region l name))
               (list (region-name r)
                     (string->symbol (format "~a-end" name))
                     (string->symbol (format "~a-size" name))
                     (string->symbol (format "~a-align" name))))))
  (define section-autos
    (append* (for/list ([s (in-list (image-layout-sections l))])
               (define n (section-name (section-module s) (section-kind s)))
               (list n
                     (string->symbol (format "~a-end" n))
                     (string->symbol (format "~a-size" n))
                     (string->symbol (format "~a-align" n))))))
  (append region-autos section-autos))

(define (auto-symbol-name? l name)
  (and (memq name (auto-symbol-names l)) #t))

;; ---------------------------------------------------------------------------
;; 纯数据（11 §4.4）

(define (path->datum p) (if (symbol? p) (list p) p))
(define (datum->path d) (cond [(symbol? d) d] [(list? d) d] [else d]))

(define (module-symbol-datum ms) (module-symbol->datum ms))

(define (image-layout->datum l)
  `(image-layout
    (version 1)
    (map ,@(path->datum (image-layout-path l)))
    ,@(for/list ([name (in-list (image-layout-region-order l))])
        (define r (layout-region l name))
        (list 'region (region-name r) (region-base r) (region-end r)
              (region-size r) (region-align r) (region-flags r)))
    ,@(for/list ([s (in-list (image-layout-sections l))])
        (list 'section (section-module s) (section-kind s) (section-region s)
              (section-base s) (section-end s) (section-size s) (section-align s)))
    ,@(for/list ([name (in-list (image-layout-symbol-order l))])
        (define s (lookup-symbol l name))
        (list 'symbol (layout-symbol-name s) (layout-symbol-addr s) (layout-symbol-end s)
              (layout-symbol-size s) (layout-symbol-align s)
              (layout-symbol-kind s) (layout-symbol-flags s)))
    ,@(for/list ([b (in-list (image-layout-binds l))])
        (list 'bind
              (module-symbol->datum (layout-binding-module-symbol b))
              (layout-binding-symbol b)
              (layout-binding-addr b)
              (layout-binding-size b)
              (layout-binding-align b)))))

(define (datum->image-layout d)
  (match d
    [(list 'image-layout
           (list 'version 1)
           (list 'map path ...)
           entries ...)
     (define regions (make-hash))
     (define region-order '())
     (define sections '())
     (define symbols (make-hash))
     (define symbol-order '())
     (define binds '())
     (for ([e (in-list entries)])
       (match e
         [(list 'region name base end size align flags)
          (hash-set! regions name (region name base end size align flags))
          (set! region-order (append region-order (list name)))]
         [(list 'section module kind reg base end size align)
          (set! sections (append sections (list (section module kind reg base end size align))))]
         [(list 'symbol name addr end size align kind flags)
          (hash-set! symbols name (layout-symbol name addr end size align kind flags))
          (set! symbol-order (append symbol-order (list name)))]
         [(list 'bind msdummy sym addr size align)
          (set! binds (append binds (list (layout-binding (datum->module-symbol msdummy)
                                                          sym addr size align))))]
         [_ (error 'imagemap "bad image-layout entry: ~a" e)]))
     (image-layout (datum->path path) regions region-order sections
                   symbols symbol-order binds)]
    [_ (error 'imagemap "bad image-layout datum")]))

(define (image-layout=? a b)
  (equal? (image-layout->datum a) (image-layout->datum b)))
