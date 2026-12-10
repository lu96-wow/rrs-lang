#lang racket/base

(require rackunit
         racket/list
         racket/match
         "../../layout/api.rkt"
         "../../common/api.rkt"
         "../../syntax/api.rkt")

(define (elab src)
  (define form (stx->datum (car (read-syntax-string src))))
  (elaborate-layout form))

(define (elab* src sizes order)
  (elaborate-layout (stx->datum (car (read-syntax-string src)))
                   #:sizes sizes #:module-order order))

(define base-map #<<SRC
(module m layout
  (region text (base #x80000000) (size #x10000) (align 16) (flags r x))
  (region data (after text)      (size #x10000) (align 16) (flags r w))
  (region bss  (after data)      (size #x10000) (align 16) (flags r w)))
SRC
)

;; region 基址与自动符号（11 §3.5）
(define l0 (elab base-map))
(check-equal? (region-base (layout-region l0 'text)) #x80000000)
(check-equal? (region-base (layout-region l0 'data)) #x80010000)
(check-equal? (region-size (layout-region l0 'bss)) #x10000)
(for ([n '(text text-end text-size text-align data data-end bss bss-align)])
  (check-not-false (lookup-symbol l0 n) (format "auto symbol ~a" n)))
(check-equal? (layout-symbol-address l0 'text-end) #x80010000)
(check-equal? (layout-symbol-address l0 'text-size) #x10000)

;; region 内分配：addr = align-up(cursor, align)，cursor 推进
(define l1 (elab #<<SRC
(module m layout
  (region text (base #x1000) (size #x1000) (align 16))
  (region data (after text) (size #x1000) (align 16))
  (symbol a (region data) (size 8))
  (symbol b (region data) (size 16) (align 16))
  (symbol c (region data) (offset 64) (size 4)))
SRC
))
(check-equal? (layout-symbol-address l1 'a) #x2000)
(check-equal? (layout-symbol-address l1 'a-end) #x2008)
(check-equal? (layout-symbol-size (lookup-symbol l1 'a)) 8)
(check-equal? (layout-symbol-address l1 'b) #x2010)   ; align 16
(check-equal? (layout-symbol-address l1 'c) #x2040)   ; offset 固定，不推进 cursor
;; offset 形式默认 size 0
(check-equal? (layout-symbol-size (lookup-symbol l1 'c)) 4)

;; region 溢出（L5/L9）
(check-exn exn:fail?
           (lambda ()
             (elab "(module m layout
                     (region data (base #x1000) (size 16))
                     (symbol a (region data) (size 8))
                     (symbol b (region data) (size 16)))")))

;; 对齐错误
(check-exn exn:fail?
           (lambda ()
             (elab "(module m layout
                     (region data (base #x1000) (size 64))
                     (symbol a (at #x1003) (size 4) (align 4)))")))

;; 重叠（显式 at 与已有范围）
(check-exn exn:fail?
           (lambda ()
             (elab "(module m layout
                     (region data (base #x1000) (size #x100))
                     (symbol a (at #x1000) (size 16))
                     (symbol b (at #x1008) (size 16)))")))

;; region 重叠
(check-exn exn:fail?
           (lambda ()
             (elab "(module m layout
                     (region a (base #x1000) (size #x100))
                     (region b (base #x1080) (size #x100)))")))

;; mexpr：符号地址、end/size/align、align-up
(define l2 (elab #<<SRC
(module m layout
  (region text (base #x4000) (size #x100) (align 16))
  (symbol a (at (addr text)) (size 8))
  (symbol b (at (+ (addr a) (size a))) (size 8))
  (symbol c (at (end text)) (size 8))
  (symbol d (at (- (end text) 8)) (size 8))
  (symbol e (at (align-up #x11 16)) (size 1)))
SRC
))
(check-equal? (layout-symbol-address l2 'a) #x4000)
(check-equal? (layout-symbol-address l2 'b) #x4008)
(check-equal? (layout-symbol-address l2 'c) #x4100)
(check-equal? (layout-symbol-address l2 'd) #x40f8)
(check-equal? (layout-symbol-address l2 'e) #x20)

;; 前向引用报错（11 §3.4）
(check-exn exn:fail?
           (lambda ()
             (elab "(module m layout
                     (region data (base #x1000) (size #x100))
                     (symbol a (at (addr b)) (size 8))
                     (symbol b (at #x1010) (size 8)))")))

;; place：v1 (4c) 只选 region，section 在 region 内紧排；默认放置补齐其余
(define sizes2 (hash '((app) data) #x20 '((app) text) #x10 '((lib) text) #x8))
(define l3 (elab* "(module m layout
                    (region text (base #x80000000) (size #x10000) (align 16) (flags r x))
                    (region data (after text) (size #x10000) (align 16) (flags r w))
                    (place app data data))"
                  sizes2 '((lib) (app))))
(define s (layout-section l3 'app 'data))
(check-not-false s)
(check-equal? (section-base s) #x80010000)
(check-equal? (section-size s) #x20)
(check-equal? (layout-symbol-address l3 'app/data) #x80010000)
(check-equal? (layout-symbol-address l3 'app/data-size) #x20)
;; 显式 place 先于默认放置；默认按 module 顺序
(check-equal? (section-base (layout-section l3 'lib 'text)) #x80000000)
(check-equal? (section-base (layout-section l3 'app 'text)) #x80000008)
(check-equal? (layout-symbol-address l3 'app/text-size) #x10)

;; place 重复
(check-exn exn:fail?
           (lambda ()
             (elab "(module m layout
                     (region data (base #x1000) (size #x1000))
                     (place a data data (size 16))
                     (place a data data (size 16)))")))

;; v1 (4c)：place 的 (size)/(at)/(align) 还没实现（4d）
(check-exn exn:fail?
           (lambda ()
             (elab* "(module m layout
                      (region text (base #x80000000) (size #x1000))
                      (place app text text (size #x10)))"
                    (hash '((app) text) #x10) '((app)))))
(check-exn exn:fail?
           (lambda ()
             (elab* "(module m layout
                      (region text (base #x80000000) (size #x2000))
                      (place app text text (at #x80001000)))"
                    (hash '((app) text) #x10) '((app)))))

;; 纯数据往返（L12）
(define l4 (elab* #<<SRC
(module prog layout
  (region text (base #x80000000) (size #x1000) (align 16) (flags r x))
  (region data (after text) (size #x1000) (align 8) (flags r w))
  (symbol uart (at #x10000000) (size 4) (kind mmio) (flags r w))
  (symbol buf (region data) (size 32) (align 8) (kind data))
  (place app text text)
  (place app data data)
  (entry (app main)))
SRC
  (hash '((app) text) #x40 '((app) data) #x20)
  '((app))))
(check-equal? (layout-entry l4) '(app main))
(define d (layout->datum l4))
(check-true (layout=? l4 (datum->layout d)))
;; 纯数据只含 symbol/number/boolean/list（L12）
(define (pure? x)
  (cond [(symbol? x) #t] [(exact-integer? x) #t] [(boolean? x) #t]
        [(null? x) #t] [(pair? x) (and (pure? (car x)) (pure? (cdr x)))] [else #f]))
(check-true (pure? d))
;; datum 里的 map 与 region 顺序 = 声明序
(check-equal? (cadr d) '(version 2))
(check-equal? (caddr d) '(path prog))
(check-equal? (list-ref d 3) '(entry (app main)))
(check-equal? (map cadr (filter (lambda (e) (and (pair? e) (eq? (car e) 'region))) d))
              '(text data))

(printf "layout-test: ok\n")

;; ---------------------------------------------------------------------------
;; 4c：size provider + 默认 placement + 开放 region

(define sizes/hash (hash '((app) text) #x20 '((lib) text) #x18))

;; 默认 placement：按 module 顺序进同名 region
(define l5 (elab* "(module m layout
                    (region text (base #x80000000) (align 16) (flags r x)))"
                  sizes/hash '((app) (lib))))
(check-equal? (section-base (layout-section l5 'app 'text)) #x80000000)
(check-equal? (section-size (layout-section l5 'app 'text)) #x20)
(check-equal? (section-base (layout-section l5 'lib 'text)) #x80000020)
(check-equal? (section-size (layout-section l5 'lib 'text)) #x18)
;; 开放 region：end = align-up(cursor, align)
(check-equal? (region-size (layout-region l5 'text)) #x40)
(check-equal? (layout-symbol-address l5 'text-end) #x80000040)
(check-equal? (layout-symbol-address l5 'app/text) #x80000000)
(check-equal? (layout-symbol-address l5 'app/text-size) #x20)

;; 显式 place 不带 (size)：用 provider 的大小
(define l6 (elab* "(module m layout
                    (region text (base #x80000000) (size #x1000) (align 16))
                    (place lib text text))"
                  sizes/hash '((app) (lib))))
(check-equal? (section-base (layout-section l6 'lib 'text)) #x80000000)
(check-equal? (section-size (layout-section l6 'lib 'text)) #x18)
(check-equal? (section-base (layout-section l6 'app 'text)) #x80000018)  ; 紧排

;; 没有 size provider、也没有 (size)/(at) ⇒ 错误
(check-exn exn:fail?
           (lambda ()
             (elab* "(module m layout
                      (region text (base #x80000000) (size #x1000))
                      (place app text text))"
                    (hash) '((app)))))

;; 默认放置需要的 region 不存在 ⇒ 错误（11 §3.2）
(check-exn exn:fail?
           (lambda ()
             (elab* "(module m layout
                      (region text (base #x80000000) (size #x1000)))"
                    (hash '((app) data) #x10) '((app))))) 

;; 开放 region 的自动符号收尾不能静默覆盖显式符号
(check-exn exn:fail?
           (lambda ()
             (elab "(module m layout
                      (region text (base #x1000) (align 16))
                      (symbol text-size (at #x2000) (size 4) (kind data)))")))

(printf "layout-test: ok (4c)\n")
