#lang racket/base

;; backend/image：固定 measure -> link -> encode 顺序，产出段字节与 flat image。
;;
;; build-program / emit-image / emit-program / build->flat-image。
;; ordered-sections 双向校验 layout 与 collect-sections（E7）。

(provide build-program
         emit-image
         emit-program
         ordered-sections
         link-symbol-address
         build->flat-image)

(require racket/list
         racket/match
         (file "/home/lu96/work/racket-s-compiler/riscv/riscv-compiler/api.rkt")
         "../common/api.rkt"
         "../types/api.rkt"
         "../core/api.rkt"
         "../layout/api.rkt"
         "sections.rkt"
         "emit.rkt")

(define (errorf fmt . args) (apply error 'backend-image fmt args))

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
