#lang racket/base

;; Pre-RA layout/relax/home-allocation pipeline for the scheme compiler.

(provide compile-scheme-prelayout-asm)

(require racket/list
         racket/vector
         "../../abi/api.rkt"
         "../rv64/layout.rkt"
         "../../../compiler/common/api.rkt"
         "../../../compiler/backend/rv64/target.rkt"
         "../../../compiler/backend/rv64/asm.rkt"
         "../../../compiler/backend/rv64-prelayout/ir.rkt"
         "../../../compiler/backend/rv64-prelayout/layout.rkt"
         "../../../compiler/backend/rv64-prelayout/relax.rkt"
         "../../../compiler/backend/rv64-prelayout/allocate.rkt"
         "../../../compiler/backend/rv64-prelayout/lower.rkt"
         "../../../refs/racket-s-compiler/riscv/riscv-compiler/api.rkt"
         "../../srt/compile.rkt"
         "../../srt/pre-emit.rkt"
         "lir.rkt"
         "liveness.rkt"
         "pre-frame.rkt"
         "pre-emit.rkt")

(define target target-rv64-base)

(define (place-clause seg labels)
  (if (null? labels)
      '()
      (list (cons 'place (cons seg labels)))))

(define (label-path-normalized l)
  (normalize-path l))

(define (prelayout-layout-spec pp)
  (define code-start rv64-image-code-start)
  (define code-end rv64-image-code-end)
  (define rodata-start rv64-image-rodata-start)
  (define rodata-end rv64-image-rodata-end)
  (define data-start rv64-image-data-start)
  (define data-end rv64-image-data-end)
  (define bss-start rv64-image-bss-start)
  (define bss-end rv64-image-bss-end)
  (define labels (scheme-prelayout-program-defined-labels pp))
  (unless (pair? labels)
    (error 'scheme-prelayout "scheme program has no code labels"))
  (define code-anchor
    (or (label-path-normalized (car labels))
        (error 'scheme-prelayout "invalid code anchor label ~s" (car labels))))
  (define spec
    `((origin ,code-start)
      (segments
       (segment (name c) (kind code)
                (start ,code-start) (end ,code-end) (align 16))
       (segment (name rodata) (kind data)
                (start ,rodata-start) (end ,rodata-end) (align 8))
       (segment (name data) (kind data)
                (start ,data-start) (end ,data-end) (align 8))
       (segment (name bss) (kind hole)
                (start ,bss-start) (end ,bss-end) (align 8)))
      (place c ,code-anchor)
      ,@(place-clause 'rodata (scheme-prelayout-program-rodata-labels pp))
      ,@(place-clause 'data (scheme-prelayout-program-data-labels pp))
      ,@(place-clause 'bss (scheme-prelayout-program-bss-labels pp))))
  (define all-data-items
    (append (expand-data (scheme-prelayout-program-rodata-rich-data pp))
            (expand-data (scheme-prelayout-program-data-rich-data pp))
            (scheme-prelayout-program-bss-items pp)))
  (values spec all-data-items))

(define (combined-layout-spec pp srt-pp)
  (define code-start rv64-image-code-start)
  (define code-end rv64-image-code-end)
  (define rodata-start rv64-image-rodata-start)
  (define rodata-end rv64-image-rodata-end)
  (define data-start rv64-image-data-start)
  (define data-end rv64-image-data-end)
  (define bss-start rv64-image-bss-start)
  (define bss-end rv64-image-bss-end)
  (define labels (scheme-prelayout-program-defined-labels pp))
  (unless (pair? labels)
    (error 'scheme-prelayout "scheme program has no code labels"))
  (define code-anchor
    (or (label-path-normalized (car labels))
        (error 'scheme-prelayout "invalid code anchor label ~s" (car labels))))
  (define rodata-labels
    (append (scheme-prelayout-program-rodata-labels pp)
            (srt-prelayout-program-rodata-labels srt-pp)))
  (define data-labels
    (append (scheme-prelayout-program-data-labels pp)
            (srt-prelayout-program-data-labels srt-pp)))
  (define bss-labels
    (append (scheme-prelayout-program-bss-labels pp)
            (srt-prelayout-program-bss-labels srt-pp)))
  (define spec
    `((origin ,code-start)
      (segments
       (segment (name c) (kind code)
                (start ,code-start) (end ,code-end) (align 16))
       (segment (name rodata) (kind data)
                (start ,rodata-start) (end ,rodata-end) (align 8))
       (segment (name data) (kind data)
                (start ,data-start) (end ,data-end) (align 8))
       (segment (name bss) (kind hole)
                (start ,bss-start) (end ,bss-end) (align 8)))
      (place c ,code-anchor)
      ,@(place-clause 'rodata rodata-labels)
      ,@(place-clause 'data data-labels)
      ,@(place-clause 'bss bss-labels)))
  (define all-data-items
    (append
     (expand-data (scheme-prelayout-program-rodata-rich-data pp))
     (expand-data (srt-prelayout-program-rodata-rich-data srt-pp))
     (expand-data (scheme-prelayout-program-data-rich-data pp))
     (expand-data (srt-prelayout-program-data-rich-data srt-pp))
     (scheme-prelayout-program-bss-items pp)
     (srt-prelayout-program-bss-items srt-pp)))
  (values spec all-data-items))

(define (make-scratch-factory)
  (define counter 0)
  (lambda (site)
    (define id
      (list 'scheme-relax-scratch counter
            (scratch-site-block-index site)
            (scratch-site-item-index site)))
    (set! counter (add1 counter))
    (pvreg id)))

(define (slice-relaxed-units relaxed unit-specs)
  (define blocks (list->vector (pcode-blocks relaxed)))
  (define total (vector-length blocks))
  (define offset 0)
  (define all-homes (make-hash))
  (define frame-sizes (make-hash))
  (define slot-counts (make-hash))
  (define available (pcode-available-registers))
  (for ([spec (in-list unit-specs)])
    (define kind (car spec))
    (define name (cadr spec))
    (define code (caddr spec))
    (define forced-pvs (cadddr spec))
    (define forced-offsets (car (cddddr spec)))
    (define base-slots (cadr (cddddr spec)))
    (define count (length (pcode-blocks code)))
    (when (> (+ offset count) total)
      (error 'scheme-prelayout "relaxed code lost blocks for unit ~a" name))
    (define unit-blocks
      (for/list ([i (in-range count)])
        (vector-ref blocks (+ offset i))))
    (set! offset (+ offset count))
    (define slice (pcode unit-blocks '()))
    (define alloc
      (allocate-pcode-homes slice
                            #:available-registers available
                            #:forced-slot forced-pvs))
    (cond
      [(eq? kind 'scheme)
       (for ([(pv r) (in-hash (pcode-allocation-colors alloc))])
         (when (hash-has-key? all-homes pv)
           (error 'scheme-prelayout "duplicate pvreg home for ~s" pv))
         (hash-set! all-homes pv (home-reg r)))
       (define max-dynamic-ordinal -1)
       (for ([(pv ord) (in-hash (pcode-allocation-slots alloc))])
         (define forced-off (hash-ref forced-offsets pv #f))
         (define home
           (cond
             [forced-off (home-slot forced-off)]
             [(> base-slots 0)
              (set! max-dynamic-ordinal (max max-dynamic-ordinal ord))
              (home-slot (scheme-frame-slot-offset (+ base-slots ord)))]
             [else
              (error 'scheme-prelayout
                     "platform unit ~a spilled virtual register ~s" name pv)]))
         (when (hash-has-key? all-homes pv)
           (error 'scheme-prelayout "duplicate pvreg home for ~s" pv))
         (hash-set! all-homes pv home))
       (define final-slots
         (+ base-slots (if (< max-dynamic-ordinal 0) 0 (add1 max-dynamic-ordinal))))
       (hash-set! slot-counts name final-slots)
       (hash-set! frame-sizes name (scheme-frame-size-for-slots final-slots))]
      [(eq? kind 'srt)
       (define homes
         (pcode-allocation-home-map
          alloc
          (lambda (pv ordinal)
            (hash-ref forced-offsets pv
                      (lambda ()
                        (error 'scheme-prelayout
                               "srt spill virtual register ~s has no preplanned slot"
                               pv))))))
       (for ([(pv home) (in-hash homes)])
         (when (hash-has-key? all-homes pv)
           (error 'scheme-prelayout "duplicate pvreg home for ~s" pv))
         (hash-set! all-homes pv home))]
      [else (error 'scheme-prelayout "unknown unit kind ~s" kind)]))
  (unless (= offset total)
    (error 'scheme-prelayout "extra blocks after unit slicing: ~a vs ~a"
           offset total))
  (values all-homes frame-sizes slot-counts))

(define (lowered-code->program-items lowered)
  (append*
   (for/list ([b (in-list (code-blocks lowered))])
     (append
      (for/list ([path (in-list (block-head b))])
        (cons 'label path))
      (block-items b)))))

(define (compile-scheme-prelayout-asm program)
  (unless (sl-program? program)
    (error 'scheme-prelayout "expected sl-program, got ~s" program))
  (define bundle (load-srt-bundle))
  (define srt-pp (srt-bundle-renamed-prelayout bundle))
  (define functions (sl-program-functions program))
  (define plans
    (for/hash ([fn (in-vector functions)])
      (define id (sl-function-id fn))
      (values id (build-scheme-pre-frame-plan fn (analyze-liveness fn)))))
  (define pp (emit-scheme-prelayout-program program plans))

  ;; Merge scheme and renamed srt pcode units in final image order BEFORE
  ;; relaxation, so cross-artifact control distances are exact.
  (define scheme-units (scheme-prelayout-program-units pp))
  (define srt-units (srt-prelayout-program-units srt-pp))
  (define unit-specs
    (append
     (for/list ([u (in-list scheme-units)])
       (list 'scheme
             (scheme-emit-unit-name u)
             (scheme-emit-unit-code u)
             (scheme-emit-unit-forced-slot-pvs u)
             (scheme-emit-unit-slot-offsets u)
             (scheme-emit-unit-base-slot-count u)))
     (for/list ([u (in-list srt-units)])
       (list 'srt
             (srt-emit-unit-name u)
             (srt-emit-unit-code u)
             (srt-emit-unit-forced-slot-pvs u)
             (srt-emit-unit-slot-offsets u)
             0))))
  (define combined-code
    (pcode
     (append* (for/list ([spec (in-list unit-specs)])
                (pcode-blocks (caddr spec))))
     '()))
  (define-values (layout-spec all-data-items)
    (combined-layout-spec pp srt-pp))
  (define relaxed
    (relax-code target combined-code all-data-items
                layout-spec '() #:make-scratch (make-scratch-factory)))
  (define-values (all-homes frame-sizes slot-counts)
    (slice-relaxed-units relaxed unit-specs))
  (define lowered (lower-code target relaxed all-homes frame-sizes))
  (check-layout-preserved target relaxed lowered layout-spec '()
                          #:data-items all-data-items)

  ;; Scheme GC metadata depends on final slot counts / frame sizes.
  (define function-metadata
    (for/list ([pair (in-list (scheme-prelayout-program-metadata-functions pp))])
      (define fn (car pair))
      (define plan (cdr pair))
      (define id (sl-function-id fn))
      (define fs (hash-ref frame-sizes id
                           (lambda ()
                             (error 'scheme-prelayout
                                    "missing final frame size for ~a" id))))
      (define sc (hash-ref slot-counts id))
      (scheme-function-metadata fn plan fs sc (make-vector sc 'value))))
  (define fn-rodata-items
    (append*
     (for/list ([m (in-list function-metadata)] [fi (in-naturals)])
       (define items (car m))
       (if (and (zero? fi)
                (pair? items)
                (equal? (car items) '(align 8)))
           (cdr items)
           items))))
  (define fn-rodata-labels
    (append* (for/list ([m (in-list function-metadata)]) (cadr m))))
  (define combined-rodata-items
    (append fn-rodata-items
            (scheme-prelayout-program-rodata-rich-data pp)
            (srt-prelayout-program-rodata-rich-data srt-pp)))
  (define combined-rodata-labels
    (append fn-rodata-labels
            (scheme-prelayout-program-rodata-labels pp)
            (srt-prelayout-program-rodata-labels srt-pp)))
  (define combined-data-items
    (append (scheme-prelayout-program-data-rich-data pp)
            (srt-prelayout-program-data-rich-data srt-pp)))
  (define combined-data-labels
    (append (scheme-prelayout-program-data-labels pp)
            (srt-prelayout-program-data-labels srt-pp)))
  (define combined-bss-items
    (append (scheme-prelayout-program-bss-items pp)
            (srt-prelayout-program-bss-items srt-pp)))
  (define combined-bss-labels
    (append (scheme-prelayout-program-bss-labels pp)
            (srt-prelayout-program-bss-labels srt-pp)))
  (define alias-labels
    (for/list ([p (in-list (srt-bundle-function-aliases bundle))])
      (car p)))
  (define combined-defined
    (append (scheme-prelayout-program-defined-labels pp)
            alias-labels
            (srt-prelayout-program-defined-labels srt-pp)))
  (define combined-source-map
    (vector-append (scheme-prelayout-program-source-map pp)
                   (srt-prelayout-program-source-map srt-pp)))
  (asm-program (lowered-code->program-items lowered)
               combined-rodata-items
               combined-defined
               combined-rodata-labels
               combined-data-items
               combined-data-labels
               combined-bss-items
               combined-bss-labels
               combined-source-map))
