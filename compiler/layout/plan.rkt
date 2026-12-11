#lang racket/base
(require "../types/api.rkt")

;; layout：布局结果的规范形式与纯数据往返（11 §3.5、§4.4、L12）
;;
;; 这里只放"链接之后的布局长什么样"：
;;   region   区间
;;   section  被 place 的 (module, kind)
;;   symbol   显式符号 + 自动符号（region / placement / symbol 各三四个）
;;   bind     layout-bind 的结果
;;
;; 纯数据形式（`layout->datum`）是跨阶段契约；struct 只用于进程内。

(provide
 (struct-out region)
 (struct-out section)
 (struct-out layout-symbol)
 (struct-out layout)
 (struct-out layout-binding)
 layout-region
 lookup-symbol
 layout-symbol-address
 layout-section
 empty-layout
 section-name
 auto-symbol-name
 auto-symbol-names-for
 auto-symbol-name?
 auto-symbol-names
 module-path-text
 layout->datum
 datum->layout
 layout=?)

(require racket/list
         racket/match
         racket/string
         "../common/api.rkt")

(struct region (name base end size align flags) #:transparent)
(struct section (module kind region base end size align) #:transparent)
(struct layout-symbol (name addr end size align kind flags) #:transparent)
(struct layout-binding (module-symbol symbol addr size align) #:transparent)

(struct layout
  (path regions region-order sections symbol-table symbol-order binds entry)
  #:transparent)
;; regions / symbol-table : hash name -> struct
;; region-order      : (listof name)，声明序
;; sections          : (listof section)，显式 place 声明序
;; symbol-order      : (listof name)，规范序（region autos → placement autos → 显式 → bind）
;; binds             : (listof layout-binding)，module 拓扑序 × layout-bind 源码序
;; entry             : #f | label-chain，layout 声明的镜像入口链

;; ---------------------------------------------------------------------------
;; 查询

(define (empty-layout)
  (layout '() (make-hash) '() '() (make-hash) '() '() #f))


(define (layout-region l name) (hash-ref (layout-regions l) name #f))
(define (lookup-symbol l name) (hash-ref (layout-symbol-table l) name #f))
(define (layout-symbol-address l name)
  (define s (lookup-symbol l name))
  (and s (layout-symbol-addr s)))

(define (path-list p) (if (symbol? p) (list p) p))

(define (layout-section l module kind)
  (findf (lambda (s) (and (equal? (section-module s) (path-list module))
                          (eq? (section-kind s) kind)))
         (layout-sections l)))

;; 11 §3.5：段 (module, kind) 的自动符号 m/s
(define (module-path-text p)
  (cond
    [(symbol? p) (symbol->string p)]
    [(list? p) (string-join (map symbol->string p) "/")]
    [else (format "~a" p)]))

(define (section-name module kind)
  (string->symbol (format "~a/~a" (module-path-text module) kind)))

(define (auto-symbol-name base suffix)
  (string->symbol (format "~a~a" base suffix)))

;; 一个布局对象对应的四个名字：本体 / -end / -size / -align。
(define (auto-symbol-names-for base)
  (list base
        (auto-symbol-name base "-end")
        (auto-symbol-name base "-size")
        (auto-symbol-name base "-align")))

;; 自动符号集合（从 regions/sections 推导；不依赖 struct 里的额外字段）
(define (auto-symbol-names l)
  (define region-autos
    (append* (for/list ([name (in-list (layout-region-order l))])
               (auto-symbol-names-for name))))
  (define section-autos
    (append* (for/list ([s (in-list (layout-sections l))])
               (auto-symbol-names-for
                (section-name (section-module s) (section-kind s))))))
  (append region-autos section-autos))

(define (auto-symbol-name? l name)
  (and (memq name (auto-symbol-names l)) #t))

;; ---------------------------------------------------------------------------
;; 纯数据（11 §4.4）

(define (path->datum p) (if (symbol? p) (list p) p))
(define (datum->path d) (cond [(symbol? d) d] [(list? d) d] [else d]))

(define (layout->datum l)
  `(layout
    (version 2)
    (path ,@(path->datum (layout-path l)))
    ,@(if (layout-entry l) (list (list 'entry (layout-entry l))) '())
    ,@(for/list ([name (in-list (layout-region-order l))])
        (define r (layout-region l name))
        (list 'region (region-name r) (region-base r) (region-end r)
              (region-size r) (region-align r) (region-flags r)))
    ,@(for/list ([s (in-list (layout-sections l))])
        (list 'section (section-module s) (section-kind s) (section-region s)
              (section-base s) (section-end s) (section-size s) (section-align s)))
    ,@(for/list ([name (in-list (layout-symbol-order l))])
        (define s (lookup-symbol l name))
        (list 'symbol (layout-symbol-name s) (layout-symbol-addr s) (layout-symbol-end s)
              (layout-symbol-size s) (layout-symbol-align s)
              (layout-symbol-kind s) (layout-symbol-flags s)))
    ,@(for/list ([b (in-list (layout-binds l))])
        (list 'bind
              (module-symbol->datum (layout-binding-module-symbol b))
              (layout-binding-symbol b)
              (layout-binding-addr b)
              (layout-binding-size b)
              (layout-binding-align b)))))

(define (datum->layout d)
  (match d
    [(list 'layout
           (list 'version 2)
           (list 'path path ...)
           entries ...)
     (define regions (make-hash))
     (define region-order-rev '())
     (define sections-rev '())
     (define symbols (make-hash))
     (define symbol-order-rev '())
     (define binds-rev '())
     (define entry #f)
     (for ([e (in-list entries)])
       (match e
         [(list 'entry chain)
          (when entry (error 'layout "duplicate entry"))
          (unless (and (list? chain) (>= (length chain) 2) (andmap symbol? chain))
            (error 'layout "bad entry label chain: ~a" chain))
          (set! entry chain)]
         [(list 'region name base end size align flags)
          (hash-set! regions name (region name base end size align flags))
          (set! region-order-rev (cons name region-order-rev))]
         [(list 'section module kind reg base end size align)
          (set! sections-rev (cons (section module kind reg base end size align) sections-rev))]
         [(list 'symbol name addr end size align kind flags)
          (hash-set! symbols name (layout-symbol name addr end size align kind flags))
          (set! symbol-order-rev (cons name symbol-order-rev))]
         [(list 'bind msdummy sym addr size align)
          (set! binds-rev
                (cons (layout-binding (datum->module-symbol msdummy)
                                      sym addr size align)
                      binds-rev))]
         [_ (error 'layout "bad layout entry: ~a" e)]))
     (layout (datum->path path) regions (reverse region-order-rev)
                   (reverse sections-rev) symbols (reverse symbol-order-rev)
                   (reverse binds-rev) entry)]
    [_ (error 'layout "bad layout datum")]))

(define (layout=? a b)
  (equal? (layout->datum a) (layout->datum b)))
