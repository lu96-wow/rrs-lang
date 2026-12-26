#lang racket/base

;; Pre-RA code layout.
;;
;; The external riscv-compiler layout pass only needs labels and item sizes.
;; We feed it a shadow code stream built explicitly from our pre-RA IR:
;;
;;   plabel  -> (label path)
;;   palign  -> (align n)
;;   other   -> (pad <fixed-size>)
;;
;; This keeps the external pass away from unknown pseudo forms and makes the
;; size contract explicit in one place (ir.rkt).  The result maps every pre-RA
;; item directly to its absolute address, so relaxation does not have to
;; re-count labels and items in the raw segment item vector.

(provide
 (struct-out layout-result)
 layout-pre-code
 layout-external-positions
 layout-item-address
 layout-label-address)

(require "../../../refs/racket-s-compiler/riscv/riscv-compiler/api.rkt"
         "ir.rkt")

(struct layout-result
  (label-addresses     ; hash label-path -> absolute address
   item-addresses)     ; vector block -> vector item -> absolute address
  #:transparent)

;; Mirrors check/check.rkt's position table: anchors + linked externs rows.
(define (collect-external-positions measured)
  (define start-of
    (for/hash ([seg (in-list (layout-segments measured))])
      (values (segment-field seg 'name) (segment-field seg 'start))))
  (define h (make-hash))
  (for ([a (in-list (layout-anchors measured))])
    (define path (cadr a))
    (define seg (caddr a))
    (define off (cadddr a))
    (define start
      (hash-ref start-of seg
                (lambda ()
                  (error 'rv64-backend
                         "anchor ~s refers to unknown segment ~a" path seg))))
    (hash-set! h path (+ start off)))
  (for ([row (in-list (or (layout-externs measured) '()))])
    (define addr (caddr row))
    (when addr (hash-set! h (cadr row) addr)))
  h)

(define (shadow-item target it frame-size-item-size)
  (cond
    [(plabel? it) (cons 'label (plabel-path it))]
    [(palign? it) (list 'align (palign-bytes it))]
    [else
     (define sz (pitem-size target it frame-size-item-size))
     (unless (exact-nonnegative-integer? sz)
       (error 'rv64-backend "item has no fixed size: ~s" it))
     (list 'pad sz)]))

(define (pcode->shadow-code target code frame-size-item-size)
  (define blocks
    (for/list ([b (in-list (pcode-blocks code))])
      (make-block (pblock-labels b)
                  (for/list ([it (in-list (pblock-items b))])
                    (shadow-item target it frame-size-item-size)))))
  (define falls
    (for/list ([f (in-list (pcode-falls code))])
      (make-fall (pfall-from f) (pfall-to f))))
  (make-code blocks falls))

(define (layout-pre-code target code layout-spec
                         [externs '()]
                         #:data-items [data-items '()]
                         #:frame-size-item-size [frame-size-item-size 8])
  (define shadow (pcode->shadow-code target code frame-size-item-size))
  (define measured (layout-program target shadow data-items layout-spec externs))
  (define code-seg
    (for/first ([seg (in-list (layout-segments measured))]
                #:when (eq? (segment-field seg 'kind) 'code))
      seg))
  (unless code-seg
    (error 'rv64-backend "layout has no code segment"))
  (define start (segment-field code-seg 'start))
  (define entries (list->vector (segment-items code-seg)))
  (define blocks (pcode-blocks code))
  (define item-addresses
    (for/vector ([b (in-list blocks)])
      (make-vector (length (pblock-items b)) #f)))
  (define idx 0)
  (for ([b (in-list blocks)] [bi (in-naturals)])
    (set! idx (+ idx (length (pblock-labels b))))
    (for ([_it (in-list (pblock-items b))] [ii (in-naturals)])
      (when (>= idx (vector-length entries))
        (error 'rv64-backend
               "layout code entries shorter than pre-RA code stream"))
      (define entry (vector-ref entries idx))
      (vector-set! (vector-ref item-addresses bi) ii
                   (+ start (cadr entry)))
      (set! idx (add1 idx))))
  (unless (= idx (vector-length entries))
    (error 'rv64-backend
           "layout code entries (~a) do not match pre-RA code items (~a)"
           (vector-length entries) idx))
  (layout-result (collect-external-positions measured) item-addresses))

(define (layout-external-positions target external-code layout-spec
                                   [externs '()]
                                   #:data-items [data-items '()])
  (collect-external-positions
   (layout-program target external-code data-items layout-spec externs)))

(define (layout-item-address lay block-index item-index)
  (vector-ref (vector-ref (layout-result-item-addresses lay) block-index)
              item-index))

(define (layout-label-address lay path)
  (hash-ref (layout-result-label-addresses lay) path #f))
