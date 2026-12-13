#lang racket/base

;; MIR -> b-section（无地址）。结构对应 backend/sections，但 code 走 MIR emit。
;;
;; 目的：先在并行路径上验证 MIR emit；主 pipeline 仍使用 backend/sections。

(provide collect-mir-sections)

(require racket/list
         racket/match
         "../common/api.rkt"
         "../types/api.rkt"
         "../core/api.rkt"
         "../layout/api.rkt"
         "../backend/api.rkt"
         "boot-labels.rkt"
         "mir.rkt"
         "emit.rkt")

(define (errorf fmt . args) (apply error 'mir-sections fmt args))

(define (code-module c) (drop-right (mir-code-label c) 1))
(define (global-module g) (drop-right (bir-global-label g) 1))

(define (data-item-labels items)
  (for/list ([it (in-list items)]
             #:when (and (pair? it) (eq? (car it) 'label)))
    (cdr it)))

(define (make-data-b-section key head items)
  (b-section key '() items (cons head (data-item-labels items)) '()))

;; 把 section 头加在第一个 code block 的 label 列表上。
(define (add-section-head head blocks)
  (match blocks
    [(cons (cons 'block (cons labels instrs)) rest)
     (cons (cons 'block (cons (cons head labels) instrs)) rest)]
    [_ (errorf "section has no code block for head ~a" head)]))

(define (make-boot-data params rt-entry-code)
  (define head boot-data-section-head)
  (define arena-size (image-params-arena-size params))
  (define heap-size (image-params-heap-size params))
  (define entry-layout (mir-code-layout rt-entry-code))
  (define frame-size (frame-layout-size entry-layout))
  (unless (<= (+ 64 frame-size) arena-size)
    (errorf "static boot frame (~a) does not fit in arena (~a)" (+ 64 frame-size) arena-size))
  (define items
    (list
     (cons 'label head)
     (cons 'label boot-arena-label) (list 'align 16)
     (list 'value 8 0) (list 'value 8 0)
     (list 'value 8 arena-size) (list 'value 8 frame-size)
     (list 'value 8 1) (list 'value 8 0)
     (list 'value 8 0) (list 'value 8 0)
     (list 'value 8 '(rt underflow))
     (list 'value 8 (append (mir-code-label rt-entry-code) '(layout)))
     (list 'value 8 0)
     (list 'fill (- arena-size 64 frame-size) 0)
     (cons 'label boot-arena-end-label)
     (cons 'label boot-heap-label) (list 'align 16)
     (list 'fill heap-size 0)
     (cons 'label boot-heap-end-label)
     (list 'align 1)))
  (make-data-b-section (list boot-data-module-path 'data) head items))

(define (code-desc-items c desc-of)
  (define d (hash-ref desc-of (mir-code-sym c)))
  (define l (mir-code-layout c))
  (append
   (list (list 'align 8) (cons 'label d))
   (list (list 'value 8 (mir-code-label c))
         (list 'value 8 (frame-layout-size l))
         (list 'value 8 (append (mir-code-label c) '(layout)))
         (list 'value 8 (length (mir-code-params c)))
         (list 'value 8 0)
         (list 'value 8 0))
   (list (list 'align 8) (cons 'label (append (mir-code-label c) '(layout))))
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

(define (make-rodata-section p codes desc-of)
  (and (pair? codes)
       (let* ([head (append p '(rodata))]
              [items (append (list (cons 'label head))
                             (append* (for/list ([c (in-list codes)])
                                        (code-desc-items c desc-of))))])
         (make-data-b-section (list p 'rodata) head items))))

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

(define (make-text-section p codes by-global by-sym desc-of image has-image? asm-native)
  (and (pair? codes)
       (let* ([head (append p '(text))]
              [parts
               (for/list ([c (in-list codes)])
                 (define-values (ins marks)
                   (emit-mir-code c by-global by-sym desc-of image has-image?
                                  #:asm-native asm-native))
                 (cons (segments->blocks (mir-code-label c) ins) marks))]
              [blocks (add-section-head head (append* (map car parts)))]
              [marks (append* (map cdr parts))])
         (b-section (list p 'text) blocks '() (list head) marks))))

(define (module-sections p codes globals by-global by-sym desc-of image has-image? asm-native)
  (filter values
          (list (make-text-section p codes by-global by-sym desc-of image has-image? asm-native)
                (make-rodata-section p codes desc-of)
                (make-data-section p globals image has-image?)
                (make-bss-section p globals))))

(define (collect-mir-sections m params [has-image? #t] [image #f]
                              #:extra-sections [extra '()]
                              #:extra-modules [extra-modules '()]
                              #:rt-entry [rt-entry-key #f]
                              #:asm-native [asm-native #f])
  (define codes (mir-module-codes m))
  (define globals (mir-module-globals m))
  (define rt-entry-code
    (and rt-entry-key
         (findf (lambda (c) (eq? (mir-code-sym c) rt-entry-key)) codes)))
  (unless rt-entry-code
    (errorf "static boot needs a bind-rt-entry target in MIR"))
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
  (define by-sym (for/hash ([c (in-list codes)]) (values (mir-code-sym c) c)))
  (define by-global
    (for/hash ([g (in-list globals)])
      (values (bir-global-label g) (bir-global-type g))))
  (define desc-of (make-hash))
  (for ([c (in-list codes)])
    (hash-set! desc-of (mir-code-sym c) (append (mir-code-label c) '(desc))))
  (define sections
    (append
     (append* (for/list ([p (in-list module-order)])
                (module-sections p
                                 (reverse (hash-ref codes-by-module p '()))
                                 (reverse (hash-ref globals-by-module p '()))
                                 by-global by-sym desc-of image has-image? asm-native)))
     extra
     (list (make-boot-data params rt-entry-code))))
  (define full-order
    (append module-order
            (for/list ([p (in-list extra-modules)]
                       #:unless (member (path-list p) module-order))
              (path-list p))))
  (values sections (cons boot-data-module-path full-order)))
