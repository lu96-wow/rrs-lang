#lang racket/base

;; Flat image built through the RISC-V backend's core flow (refs path).
;;
;;   our asm items + data items
;;     -> upstream program-items / data-items / layout-spec
;;     -> core-flow: validate -> layout -> check -> bind-labels -> encode
;;     -> build
;;     -> flat image + symbols
;;
;; `relax.rkt` selects short or explicit long control forms before layout;
;; `asm-upstream.rkt` is the single asm -> upstream conversion and size
;; boundary.  This file only assembles sections and runs the upstream flow.

(provide image?
         make-image
         image-base
         image-entry
         image-segments
         image-text
         image-data
         image-symbols
         image-bytes
         image->bytes
         default-image-base
         data-label? align-item? value-item? reserve-item? bytes-item?
         data-item->upstream data-items-size build->image)

(require racket/list
         "../common/sexp.rkt"
         racket/bytes
         "asm.rkt"
         "asm-upstream.rkt"
         "relax.rkt"
         "riscv-api.rkt")

(define default-image-base #x80200000)


(define (image? x) (tagged-list? x 'image))
(define (image-base i) (tagged-field i 'base))
(define (image-entry i) (tagged-field i 'entry))
(define (image-segments i) (tagged-field i 'segments))
(define (image-symbols i) (tagged-field i 'symbols))
(define (image-bytes i) (tagged-field i 'bytes))
(define (image->bytes i) (image-bytes i))
(define (image-text i)
  (findf (lambda (s) (eq? (cadr s) 'code)) (image-segments i)))
(define (image-data i)
  (findf (lambda (s) (eq? (cadr s) 'data)) (image-segments i)))

(define (align-up n a)
  (if (zero? a) n (* a (quotient (+ n (sub1 a)) a))))

;; ---------------------------------------------------------------------------
;; data item predicates

(define (data-label? x) (asm-label? x))
(define (align-item? x) (and (pair? x) (eq? (car x) 'align)))
(define (value-item? x) (and (pair? x) (eq? (car x) 'value)))
(define (reserve-item? x) (and (pair? x) (eq? (car x) 'reserve)))
(define (bytes-item? x) (and (pair? x) (eq? (car x) 'bytes)))

;; ---------------------------------------------------------------------------
;; data items -> upstream

(define (data-item->upstream it)
  (cond
    [(data-label? it) (asm-label->upstream it)]
    [(align-item? it) (list 'align (cadr it))]
    [(value-item? it) (list 'value (cadr it) (caddr it))]
    ;; v1 has no hole segment: zero-fill reserve in the data segment.
    [(reserve-item? it) (list 'fill (cadr it) 0)]
    [(bytes-item? it) (cons 'bytes (bytes->list (cadr it)))]
    [else (raise-arguments-error 'image "bad data item" "item" it)]))

(define (data-items-size items)
  (for/fold ([cursor 0]) ([it (in-list items)])
    (cond
      [(data-label? it) cursor]
      [(align-item? it) (align-up cursor (cadr it))]
      [(value-item? it) (+ cursor (cadr it))]
      [(reserve-item? it) (+ cursor (cadr it))]
      [(bytes-item? it) (+ cursor (bytes-length (cadr it)))]
      [else (raise-arguments-error 'image "bad data item" "item" it)])))

;; ---------------------------------------------------------------------------
;; build -> image

(define (build-link build)
  (or (assq 'link (cdr build))
      (raise-arguments-error 'image "build has no link table" "build" build)))

(define (build-symbols build)
  (for/list ([row (in-list (cddr (build-link build)))]
             #:when (eq? (car row) 'symbol))
    (list (cadr row) (caddr row))))

(define (build-base build)
  (define base-row (assq 'base (cdr (build-link build))))
  (if base-row (cadr base-row) default-image-base))

(define (build-segments build)
  (for/list ([row (in-list (cdr build))] #:when (eq? (car row) 'segment))
    row))

(define (segment-field seg key)
  (define row (assq key (cdr seg)))
  (and row (cadr row)))

(define (segment-bytes seg)
  (define b (segment-field seg 'bytes))
  (cond
    [(bytes? b) b]
    [(list? b) (list->bytes b)]
    [else (raise-arguments-error 'image "bad segment bytes" "segment" seg)]))

(define (flatten-build build)
  (define segments
    (sort (build-segments build) < #:key (lambda (s) (segment-field s 'start))))
  (define base (build-base build))
  (define-values (chunks-rev _cursor)
    (for/fold ([chunks '()] [cursor base])
              ([seg (in-list segments)] [i (in-naturals)])
      (define start (segment-field seg 'start))
      (define size (segment-field seg 'size))
      (define kind (segment-field seg 'kind))
      (define chunks*
        (if (> start cursor)
            (cons (make-bytes (- start cursor) 0) chunks)
            chunks))
      (define chunks**
        (cond
          [(eq? kind 'hole)
           ;; hole is address-only.  If it is not last, materialize zeros so
           ;; the following segment lands at its declared address.
           (if (< (add1 i) (length segments))
               (cons (make-bytes size 0) chunks*)
               chunks*)]
          [else
           (define bs (segment-bytes seg))
           (unless (= (bytes-length bs) size)
             (raise-arguments-error 'image "segment size mismatch"
                                    "name" (segment-field seg 'name)
                                    "size" size
                                    "bytes" (bytes-length bs)))
           (cons bs chunks*)]))
      (values chunks** (+ start size))))
  (apply bytes-append (reverse chunks-rev)))

(define (build->image build base [entry-label 'boot])
  (define symbols (build-symbols build))
  (define entry-key (if (list? entry-label) entry-label (list entry-label)))
  (define entry
    (or (let ([p (assoc entry-key symbols)]) (and p (cadr p)))
        base))
  (define segments
    (for/list ([seg (in-list (build-segments build))])
      (list (segment-field seg 'name)
            (segment-field seg 'kind)
            (segment-field seg 'start)
            (segment-field seg 'size)
            (if (eq? (segment-field seg 'kind) 'hole)
                #""
                (segment-bytes seg)))))
  (define flat (flatten-build build))
  (list 'image
        (list 'base base)
        (list 'entry entry)
        (list 'segments segments)
        (list 'symbols symbols)
        (list 'bytes flat)))

;; ---------------------------------------------------------------------------
;; entry

(define (make-image code-items data-items #:base [base default-image-base])
  ;; Always give the data segment an anchor label, so place can find it.
  ;; rt has no GC/layout metadata; frame offsets stay compile-time only.
  (define data-items*
    (append (list (asm-label 'data-start))
            data-items))

  (define-values (relaxed-code _relax-info) (relax-code code-items))
  (define program-items (asm-items->program-items relaxed-code))
  (define code (blockify program-items))
  (define first-label (findf (lambda (it) (eq? (car it) 'label)) program-items))
  (unless first-label
    (raise-arguments-error 'image "code has no label" "items" code-items))
  (define text-size (asm-items-size relaxed-code))
  (define data-size (data-items-size data-items*))
  (define upstream-data (map data-item->upstream data-items*))
  (define data-chains
    (for/list ([it (in-list data-items*)] #:when (data-label? it))
      (asm-label-chain (asm-label-name it))))

  (define layout-spec
    (list (list 'origin base)
          (list 'segments
                (list 'segment
                      (list 'name 'text) (list 'kind 'code)
                      (list 'start base) (list 'size text-size)
                      (list 'align 16))
                (list 'segment
                      (list 'name 'data) (list 'kind 'data)
                      (list 'size data-size) (list 'align 16)))
          (list 'place 'text (cdr first-label))
          (cons 'place (cons 'data data-chains))))

  (define build
    (riscv-compile
     (list (cons 'code code)
           (cons 'data-items upstream-data)
           (cons 'layout-spec layout-spec))))
  (build->image build base))
