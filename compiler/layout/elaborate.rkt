#lang racket/base
(require "../types/api.rkt")

;; layout：声明 + size provider → layout（11 §2–§4）
;;
;; 4c 起支持：
;;   - region：`(size …)` 可省略（开放 region，end = cursor）
;;   - symbol：`(at e)` / `(region r)(offset e)` / `(region r)(size e)`（cursor 分配）
;;   - place：`(size n)` 容量 / `(at e)` 固定 / 都不写 = 用 size provider 的实际大小
;;   - 默认 placement：未 place 的 (module, kind) 按 module 顺序进同名 region（11 §3.2）
;;   - 自动符号：r/r-end/r-size/r-align、m/s…、x/x-end/x-size/x-align
;;   - `#:pre-place`：driver 用来放 boot 段（(d boot) text/bss）
;;
;; sizes : hash (list module-path kind) -> 字节数（由 backend/sections 的 measure 提供）

(provide (struct-out region)
         (struct-out section)
         (struct-out layout-symbol)
         (struct-out layout)
         (struct-out layout-binding)
         elaborate-layout
         layout-region
         lookup-symbol
         layout-symbol-address
         layout-section
         section-name
         auto-symbol-name?
         auto-symbol-names
         module-path-text
         empty-layout
         layout->datum
         datum->layout
         layout=?)

(require racket/list
         racket/match
         "mexpr.rkt"
         "plan.rkt"
         "../common/api.rkt")

;; 说明：struct/访问器、datum 往返都在 layout.rkt；这里只 re-provide。

(define (err fmt . args) (apply error 'layout (string-append "layout: " fmt) args))

(define (pow2? n) (and (exact-positive-integer? n) (zero? (bitwise-and n (sub1 n)))))
(define (path-list p) (if (symbol? p) (list p) p))
(define (align-up n a) (* a (quotient (+ n (sub1 a)) a)))

(struct rstate (name base size align flags cursor) #:mutable)
;; size 为 #f 表示开放 region

;; ---------------------------------------------------------------------------

(define (elaborate-layout form
                         #:sizes [sizes (hash)]
                         #:module-order [module-order '()]
                         #:pre-place [pre-place '()])
  (define body (module-form-body form))
  (define regions (make-hash))
  (define region-order '())
  (define region-auto-names (make-hash))  ; region 自己创建的自动符号；收尾可覆盖
  (define env (make-hash))                ; mexpr: name -> mexpr-value
  (define symbols (make-hash))
  (define explicit-order-rev '())
  (define sections-rev '())
  (define placed (make-hash))             ; (list module kind) -> section

  (define (region-of name)
    (or (hash-ref regions name #f) (err "unknown region ~a" name)))

  ;; ---- 1) region（基址只引用更早的 region，11 §3.4）
  (for ([d (in-list body)] #:when (and (pair? d) (eq? (car d) 'region)))
    (match-define (list 'region name opts ...) d)
    (when (hash-has-key? regions name) (err "duplicate region ~a" name))
    (define base-opt (findf (lambda (o) (and (pair? o) (eq? (car o) 'base))) opts))
    (define after-opt (findf (lambda (o) (and (pair? o) (eq? (car o) 'after))) opts))
    (define size-opt (findf (lambda (o) (and (pair? o) (eq? (car o) 'size))) opts))
    (define align-opt (findf (lambda (o) (and (pair? o) (eq? (car o) 'align))) opts))
    (define flags-opt (findf (lambda (o) (and (pair? o) (eq? (car o) 'flags))) opts))
    (unless (or base-opt after-opt) (err "region ~a needs (base …) or (after …)" name))
    (define align (if align-opt (eval-mexpr env (cadr align-opt)) 1))
    (unless (pow2? align) (err "region ~a: align must be a power of two" name))
    (define size (and size-opt (eval-mexpr env (cadr size-opt))))
    (when (and size (not (and (exact-integer? size) (>= size 1))))
      (err "region ~a: size must be >= 1" name))
    (define base
      (cond
        [base-opt (eval-mexpr env (cadr base-opt))]
        [else
         (define prev (hash-ref regions (cadr after-opt) #f))
         (unless prev (err "region ~a: (after ~a) must reference an earlier region"
                           name (cadr after-opt)))
         (unless (rstate-size prev)
           (err "region ~a: (after ~a) needs an explicit size on ~a" name (cadr after-opt) (cadr after-opt)))
         (align-up (+ (rstate-base prev) (rstate-size prev)) align)]))
    (unless (zero? (modulo base align))
      (err "region ~a: base #x~x is not aligned to ~a" name base align))
    (define flags (if flags-opt (cdr flags-opt) '()))
    (define rs (rstate name base size align flags base))
    (hash-set! regions name rs)
    (set! region-order (append region-order (list name)))
    ;; region 自动符号：end/size 在开放 region 上暂缺
    (define kind (if (memq 'x flags) 'code 'data))
    (define (add-region-sym! n addr sz al)
      (define s (layout-symbol n addr (if sz (+ addr sz) #f) sz al kind flags))
      (hash-set! symbols n s)
      (hash-set! env n (mexpr-value addr (if sz (+ addr sz) #f) sz al))
      (hash-set! region-auto-names n #t))
    (add-region-sym! name base size align)
    (add-region-sym! (auto-symbol-name name "-align") align 0 1)
    (when size
      (add-region-sym! (auto-symbol-name name "-end") (+ base size) 0 1)
      (add-region-sym! (auto-symbol-name name "-size") size 0 1)))

  (unless (pair? region-order) (err "layout has no regions"))

  (define (size-of module kind)
    (hash-ref sizes (list (path-list module) kind) #f))

  (define (alloc-in! rs n align what)
    (define a (max 1 align))
    (define base (align-up (rstate-cursor rs) a))
    (define end (+ base n))
    (when (and (rstate-size rs) (> end (+ (rstate-base rs) (rstate-size rs))))
      (err "~a does not fit in region ~a (needs up to #x~x, region ends #x~x)"
           what (rstate-name rs) end (+ (rstate-base rs) (rstate-size rs))))
    (set-rstate-cursor! rs end)
    (values base end))

  (define (register-section! module kind region base size align capacity)
    ;; size = 实际占用；capacity = 显式容量（#f 表示没有）
    (when (hash-has-key? placed (list (path-list module) kind))
      (err "duplicate place for (~a ~a)" module kind))
    (define sec (section (path-list module) kind (rstate-name region) base (+ base size) size align))
    (hash-set! placed (list (path-list module) kind) sec)
    (set! sections-rev (cons sec sections-rev))
    sec)

  ;; ---- 2) pre-place（boot 段；由 driver 传入，先于源码声明）
  (for ([p (in-list pre-place)])
    (match-define (list module kind region-name size) p)
    (define rs (region-of region-name))
    (define-values (base end) (alloc-in! rs size 1 (format "(~a ~a)" module kind)))
    (register-section! module kind rs base size 16 #t))

  ;; ---- 3) 源码声明顺序：symbol / place
  (define (add-explicit-symbol! name addr end size align kind flags)
    (when (hash-has-key? symbols name) (err "duplicate symbol ~a" name))
    (define s (layout-symbol name addr end size align kind flags))
    (hash-set! symbols name s)
    (hash-set! env name (mexpr-value addr end size align))
    (set! explicit-order-rev (cons name explicit-order-rev))
    (for ([sn (in-list (rest (auto-symbol-names-for name)))]
          [a2 (list end size align)]
          [sz (list 0 0 0)])
      (when (hash-has-key? symbols sn) (err "auto symbol ~a collides with an explicit symbol" sn))
      (define s2 (layout-symbol sn a2 a2 sz 1 kind flags))
      (hash-set! symbols sn s2)
      (hash-set! env sn (mexpr-value a2 a2 sz 1))))

  (for ([d (in-list body)]
        #:when (and (pair? d) (memq (car d) '(place symbol))))
    (match d
      [(list 'symbol name loc opts ...)
       (when (hash-has-key? symbols name) (err "duplicate symbol ~a" name))
       (define size-opt (findf (lambda (o) (and (pair? o) (eq? (car o) 'size))) opts))
       (define align-opt (findf (lambda (o) (and (pair? o) (eq? (car o) 'align))) opts))
       (define kind-opt (findf (lambda (o) (and (pair? o) (eq? (car o) 'kind))) opts))
       (define flags-opt (findf (lambda (o) (and (pair? o) (eq? (car o) 'flags))) opts))
       (define off-opt (findf (lambda (o) (and (pair? o) (eq? (car o) 'offset))) opts))
       (define kind (or (and kind-opt (cadr kind-opt))
                        (if (eq? (car loc) 'at) 'mmio 'data)))
       (unless (memq kind '(code data bss mmio)) (err "symbol ~a: bad kind ~a" name kind))
       (define flags (if flags-opt (cdr flags-opt) '()))
       (define align (if align-opt (eval-mexpr env (cadr align-opt)) 1))
       (unless (pow2? align) (err "symbol ~a: align must be a power of two" name))
       (define-values (addr end)
         (match loc
           [(list 'at e)
            (define a (eval-mexpr env e))
            (define n (if size-opt (eval-mexpr env (cadr size-opt)) 0))
            (values a (+ a n))]
           [(list 'region r)
            (define rs (region-of r))
            (cond
              [off-opt
               (define a (+ (rstate-base rs) (eval-mexpr env (cadr off-opt))))
               (define n (if size-opt (eval-mexpr env (cadr size-opt)) 0))
               (values a (+ a n))]
              [size-opt
               (define n (eval-mexpr env (cadr size-opt)))
               (alloc-in! rs n align name)]
              [else (err "symbol ~a: (region ~a) needs (offset …) or (size …)" name r)])]
           [_ (err "symbol ~a: bad location ~a" name loc)]))
       (unless (zero? (modulo addr align))
         (err "symbol ~a: addr #x~x is not aligned to ~a" name addr align))
       (add-explicit-symbol! name addr end (- end addr) align kind flags)]
      [(list 'place module kindname reg-name opts ...)
       (unless (memq kindname '(text rodata data bss))
         (err "place section must be text/rodata/data/bss: ~a" kindname))
       (define rs (region-of reg-name))
       (when (pair? opts)
         (err "v1 (4c): place options (size/at/align) are not implemented yet: ~a"
              (cons 'place (cons module (cons kindname (cons reg-name opts))))))
       (define actual (size-of module kindname))
       (unless actual
         (err "place (~a ~a): size provider has no size for this section" module kindname))
       (define-values (base end) (alloc-in! rs actual 1 (format "(~a ~a)" module kindname)))
       (register-section! module kindname rs base actual 1 #f)]))

  ;; ---- 4) 默认 placement（11 §3.2 末）
  (for* ([module (in-list module-order)]
         [kind (in-list '(text rodata data bss))])
    (unless (hash-has-key? placed (list (path-list module) kind))
      (define actual (size-of module kind))
      (when (and actual (> actual 0))
        (define rs (hash-ref regions kind #f))
        (unless rs
          (err "default placement of (~a ~a): no region named ~a" module kind kind))
        (define-values (base end) (alloc-in! rs actual 1 (format "(~a ~a)" module kind)))
        (register-section! module kind rs base actual 16 #f))))

  ;; 声明序定稿：section 顺序 = 显式 place 源码序 → 默认 placement；
  ;; explicit-order 只含显式 symbol，顺序 = 源码序。
  (define explicit-order (reverse explicit-order-rev))
  (define sections (reverse sections-rev))

  ;; ---- 5) 开放 region 收尾（11 §4.2 第 4 步）+ region 自动符号定稿
  (for ([name (in-list region-order)])
    (define rs (hash-ref regions name))
    (unless (rstate-size rs)
      (define end (align-up (rstate-cursor rs) (rstate-align rs)))
      (set-rstate-size! rs (- end (rstate-base rs)))))
  (for ([name (in-list region-order)])
    (define rs (hash-ref regions name))
    (define base (rstate-base rs))
    (define size (rstate-size rs))
    (define end (+ base size))
    (define align (rstate-align rs))
    (define kind (if (memq 'x (rstate-flags rs)) 'code 'data))
    (for ([sn (in-list (auto-symbol-names-for name))]
          [addr (list base end size align)]
          [sz (list size 0 0 0)])
      ;; region 自动符号可以覆盖步骤 1 的临时值；显式符号则不能。
      (define existing (hash-ref symbols sn #f))
      (when (and existing (not (hash-has-key? region-auto-names sn)))
        (err "auto symbol ~a collides with an explicit symbol" sn))
      (hash-set! symbols sn (layout-symbol sn addr (+ addr sz) sz 1 kind (rstate-flags rs)))
      (hash-set! env sn (mexpr-value addr (+ addr sz) sz 1))))

  ;; ---- 6) 区间检查（L5/L9）
  (define region-list (for/list ([n (in-list region-order)]) (hash-ref regions n)))
  (define sorted (sort region-list < #:key rstate-base))
  (for ([a (in-list sorted)] [b (in-list (if (null? sorted) '() (cdr sorted)))])
    (when (> (+ (rstate-base a) (rstate-size a)) (rstate-base b))
      (err "region ~a overlaps region ~a" (rstate-name a) (rstate-name b))))
  (define ranges
    (append
     (for/list ([n (in-list explicit-order)])
       (define s (hash-ref symbols n))
       (and (> (layout-symbol-size s) 0)
            (list (layout-symbol-addr s) (layout-symbol-end s) (layout-symbol-name s))))
     (for/list ([s (in-list sections)])
       (and (> (section-size s) 0)
            (list (section-base s) (section-end s)
                  (section-name (section-module s) (section-kind s)))))))
  (define ranges* (sort (filter values ranges) < #:key car))
  (for ([a (in-list ranges*)] [b (in-list (if (null? ranges*) '() (cdr ranges*)))])
    (when (> (cadr a) (car b))
      (err "layout ranges overlap: ~a [#x~x,#x~x) and ~a [#x~x,#x~x)"
           (caddr a) (car a) (cadr a) (caddr b) (car b) (cadr b))))

  ;; ---- 7) section 自动符号
  (for ([s (in-list sections)])
    (define n (section-name (section-module s) (section-kind s)))
    (define kind (case (section-kind s) [(text) 'code] [(bss) 'bss] [else 'data]))
    (define flags (rstate-flags (region-of (section-region s))))
    (for ([sn (in-list (auto-symbol-names-for n))]
          [addr (list (section-base s) (section-end s) (section-size s) (section-align s))]
          [sz (list (section-size s) 0 0 0)])
      (when (hash-has-key? symbols sn) (err "auto symbol ~a collides with another symbol" sn))
      (hash-set! symbols sn (layout-symbol sn addr (+ addr sz) sz 1 kind flags))))

  ;; ---- 8) 规范 symbol 顺序：region autos → section autos → 显式
  (define final-order
    (append
     (append* (for/list ([n (in-list region-order)])
                (auto-symbol-names-for n)))
     (append* (for/list ([s (in-list sections)])
                (auto-symbol-names-for (section-name (section-module s) (section-kind s)))))
     (append* (for/list ([n (in-list explicit-order)])
                (auto-symbol-names-for n)))))
  (define seen (make-hash))
  (for ([n (in-list final-order)])
    (when (hash-has-key? seen n) (err "duplicate layout symbol ~a" n))
    (hash-set! seen n #t))

  ;; ---- 9) entry：layout 声明镜像入口 label chain（0 或 1）
  (define entry-forms
    (for/list ([d (in-list body)]
               #:when (and (pair? d) (eq? (car d) 'entry)))
      d))
  (when (> (length entry-forms) 1)
    (err "duplicate (entry …) declaration"))
  (define entry
    (and (pair? entry-forms)
         (match (car entry-forms)
           [(list 'entry chain)
            (unless (and (list? chain) (>= (length chain) 2) (andmap symbol? chain))
              (err "entry must be a label chain (module-path ... label): ~a" chain))
            chain]
           [_ (err "bad entry form: ~a" (car entry-forms))])))

  (layout (module-form-path form)
                (for/hash ([rs (in-list region-list)])
                  (values (rstate-name rs)
                          (region (rstate-name rs) (rstate-base rs)
                                  (+ (rstate-base rs) (rstate-size rs))
                                  (rstate-size rs) (rstate-align rs) (rstate-flags rs))))
                region-order sections symbols final-order '() entry))

