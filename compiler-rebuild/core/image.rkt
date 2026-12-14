#lang racket/base

;; Flat image built through the RISC-V backend's core flow (refs path).
;;
;;   our asm items + data items
;;     -> upstream program-items / data-items / layout-spec
;;     -> core-flow: validate -> layout -> check -> bind-labels -> encode
;;     -> build
;;     -> flat image + symbols
;;
;; Short forms are chosen here (`j` -> `jal x0`, branches stay B-type,
;; `la` -> `la-pcrel`).  Long forms / relaxation are later work.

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
         default-image-base)

(require racket/list
         racket/bytes
         "asm.rkt"
         "riscv-api.rkt")

(define default-image-base #x80200000)

(define (tagged? x tag) (and (pair? x) (eq? (car x) tag)))
(define (field x key) (cadr (assq key (cdr x))))

(define (image? x) (tagged? x 'image))
(define (image-base i) (field i 'base))
(define (image-entry i) (field i 'entry))
(define (image-segments i) (field i 'segments))
(define (image-symbols i) (field i 'symbols))
(define (image-bytes i) (field i 'bytes))
(define (image->bytes i) (image-bytes i))
(define (image-text i)
  (findf (lambda (s) (eq? (cadr s) 'code)) (image-segments i)))
(define (image-data i)
  (findf (lambda (s) (eq? (cadr s) 'data)) (image-segments i)))

(define (align-up n a)
  (if (zero? a) n (* a (quotient (+ n (sub1 a)) a))))

;; ---------------------------------------------------------------------------
;; our labels -> upstream chains

(define (label-chain x)
  (cond
    [(symbol? x) (list x)]
    [(string? x) (list x)]
    [(exact-integer? x) (list x)]
    [(pair? x) (append* (map label-chain x))]
    [else (raise-arguments-error 'image "bad label component" "label" x)]))

(define (data-label? x) (asm-label? x))
(define (align-item? x) (and (pair? x) (eq? (car x) 'align)))
(define (value-item? x) (and (pair? x) (eq? (car x) 'value)))
(define (reserve-item? x) (and (pair? x) (eq? (car x) 'reserve)))
(define (bytes-item? x) (and (pair? x) (eq? (car x) 'bytes)))

;; ---------------------------------------------------------------------------
;; asm -> upstream program items

(define (asm-label->upstream it)
  (cons 'label (label-chain (asm-label-name it))))

(define (asm-insn->upstream it)
  (define op (asm-insn-mnemonic it))
  (define ops (asm-insn-operands it))
  (case op
    [(li) (list 'li (car ops) (cadr ops))]
    [(la)
     (list 'la-pcrel (car ops)
           (label-chain (asm-sym-label (cadr ops))))]
    [(j)
     (list 'jal 'x0 (label-chain (asm-sym-label (car ops))))]
    [(beq bne blt bge bltu bgeu)
     (list op
           (label-chain (asm-sym-label (caddr ops)))
           (car ops)
           (cadr ops))]
    [(sb sh sw sd)
     ;; our order: (src base off); native: (off base src)
     (list op (caddr ops) (cadr ops) (car ops))]
    [else
     (cons op ops)]))

(define (asm-items->program-items items)
  (for/list ([it (in-list items)])
    (cond
      [(asm-label? it) (asm-label->upstream it)]
      [(asm-insn? it) (asm-insn->upstream it)]
      ;; inline asm keeps native order and is handed upstream unchanged
      [(asm-raw? it) (asm-raw-datum it)]
      [else (raise-arguments-error 'image "bad asm item" "item" it)])))

(define (code-items-size program-items)
  (for/fold ([n 0]) ([it (in-list program-items)])
    (if (eq? (car it) 'label)
        n
        (+ n (riscv-instruction-size it)))))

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

(define (layout-label-refs code-items)
  (remove-duplicates
   (for/list ([it (in-list code-items)]
              #:when (asm-insn? it)
              #:when (eq? (asm-insn-mnemonic it) 'la)
              #:do [(define ops (asm-insn-operands it))
                    (define target (and (pair? (cdr ops)) (cadr ops)))
                    (define label (and target (asm-sym? target)
                                       (asm-sym-label target)))]
              #:when (and label (pair? label) (eq? (car label) 'layout)))
     label)))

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
  (define segments (sort (build-segments build) < #:key (lambda (s) (segment-field s 'start))))
  (define base (build-base build))
  (define chunks-rev '())
  (define cursor base)
  (for ([seg (in-list segments)] [i (in-naturals)])
    (define start (segment-field seg 'start))
    (define size (segment-field seg 'size))
    (define kind (segment-field seg 'kind))
    (when (> start cursor)
      (set! chunks-rev (cons (make-bytes (- start cursor) 0) chunks-rev)))
    (cond
      [(eq? kind 'hole)
       ;; hole is address-only.  If it is not last, materialize zeros so the
       ;; following segment lands at its declared address.
       (when (< (add1 i) (length segments))
         (set! chunks-rev (cons (make-bytes size 0) chunks-rev)))]
      [else
       (define bs (segment-bytes seg))
       (unless (= (bytes-length bs) size)
         (raise-arguments-error 'image "segment size mismatch"
                                "name" (segment-field seg 'name)
                                "size" size
                                "bytes" (bytes-length bs)))
       (set! chunks-rev (cons bs chunks-rev))])
    (set! cursor (+ start size)))
  (apply bytes-append (reverse chunks-rev)))

(define (build->image build base)
  (define symbols (build-symbols build))
  (define entry
    (or (let ([p (assoc (list 'boot) symbols)]) (and p (cadr p)))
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
  ;; Layout labels referenced by `la` get a zero descriptor for now.
  (define existing (for/list ([it (in-list data-items)] #:when (data-label? it))
                     (asm-label-name it)))
  (define missing
    (for/list ([l (in-list (layout-label-refs code-items))]
               #:unless (member l existing))
      l))
  (define auto-data
    (append* (for/list ([l (in-list missing)])
               (list (asm-label l) (list 'value 8 0)))))

  ;; Always give the data segment an anchor label, so place can find it.
  (define data-items*
    (append (list (asm-label 'data-start))
            auto-data
            data-items))

  (define program-items (asm-items->program-items code-items))
  (define code (blockify program-items))
  (define first-label (findf (lambda (it) (eq? (car it) 'label)) program-items))
  (unless first-label
    (raise-arguments-error 'image "code has no label" "items" code-items))
  (define text-size (code-items-size program-items))
  (define data-size (data-items-size data-items*))
  (define upstream-data (map data-item->upstream data-items*))
  (define data-chains
    (for/list ([it (in-list data-items*)] #:when (data-label? it))
      (label-chain (asm-label-name it))))

  (define layout-spec
    (list (list 'origin base)
          (list 'segments
                (list 'segment
                      (list 'name 'text) (list 'kind 'code)
                      (list 'start base) (list 'size text-size)
                      (list 'align 16))
                (list 'segment
                      (list 'name 'data) (list 'kind 'data)
                      (list 'size data-size) (list 'align 8)))
          (list 'place 'text (cdr first-label))
          (cons 'place (cons 'data data-chains))))

  (define build
    (riscv-compile
     (list (cons 'code code)
           (cons 'data-items upstream-data)
           (cons 'layout-spec layout-spec))))
  (build->image build base))
