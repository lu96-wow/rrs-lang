#lang racket/base

;; Pre-layout rt backend pipeline:
;;
;;   optimized LIR
;;     -> liveness + pre-frame plan (fixed home slots, forced call/asm slots)
;;     -> pre-emitter (pcode with fixed-size home accesses + short controls)
;;     -> layout + pre-RA branch relaxation (scratch pvregs)
;;     -> per-unit home allocation (scratch colored first, live-across forced)
;;     -> lower-code (ordinary asm, layout preserved)
;;     -> prelayout image (validate/layout/check/bind/encode, no old relax)

(provide compile-rt-lir-prelayout-asm
         (struct-out rt-prelayout-metadata)
         compile-rt-lir-prelayout-image
         compile-rt-lir-prelayout-result)

(require racket/list
         racket/vector
         "../../abi/api.rkt"
         "../../common/api.rkt"
         "../../lang/rt/diagnostic.rkt"
         "../rt/ir.rkt"
         "../rt/liveness.rkt"
         "../rv64/asm.rkt"
         "../rv64/target.rkt"
         "../../../refs/racket-s-compiler/riscv/riscv-compiler/api.rkt"
         "ir.rkt"
         "layout.rkt"
         "relax.rkt"
         "allocate.rkt"
         "lower.rkt"
         "rt-frame.rkt"
         "rt-emit.rkt"
         "image.rkt")

(define target target-rv64-base)

(struct rt-prelayout-metadata
  (frame-layouts globals)
  #:transparent)

(define (as-name x)
  (cond [(symbol? x) x]
        [(string? x) (string->symbol x)]
        [else (format "~a" x)]))

(define (place-clause seg labels)
  (if (null? labels)
      '()
      (list (cons 'place (cons seg labels)))))

(define (prelayout-layout-spec pp)
  (define code-start rv64-image-code-start)
  (define code-end rv64-image-code-end)
  (define rodata-start rv64-image-rodata-start)
  (define rodata-end rv64-image-rodata-end)
  (define data-start rv64-image-data-start)
  (define data-end rv64-image-data-end)
  (define bss-start rv64-image-bss-start)
  (define bss-end rv64-image-bss-end)
  (define labels (prelayout-program-defined-labels pp))
  (define code-anchor
    (or (for/first ([l (in-list labels)]
                    #:when (equal? (normalize-path l) '(rt_boot)))
          (normalize-path (car (prelayout-program-defined-labels pp))))
        '(rt_boot)))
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
      ,@(place-clause 'rodata (prelayout-program-rodata-labels pp))
      ,@(place-clause 'data (prelayout-program-data-labels pp))
      ,@(place-clause 'bss (prelayout-program-bss-labels pp))))
  (define all-data-items
    (append (expand-data (prelayout-program-rodata-rich-data pp))
            (expand-data (prelayout-program-data-rich-data pp))
            (prelayout-program-bss-items pp)))
  (values spec all-data-items))

(define (make-scratch-factory)
  (define counter 0)
  (lambda (site)
    (define id
      (list 'relax-scratch counter
            (scratch-site-block-index site)
            (scratch-site-item-index site)))
    (set! counter (add1 counter))
    (pvreg id)))

(define (slice-relaxed-units relaxed units)
  (define blocks (list->vector (pcode-blocks relaxed)))
  (define total (vector-length blocks))
  (define offset 0)
  (define all-homes (make-hash))
  (define allocs '())
  (define available (pcode-available-registers))
  (for ([u (in-list units)])
    (define count (length (pcode-blocks (emit-unit-code u))))
    (when (> (+ offset count) total)
      (error 'rt-prelayout "relaxed code lost blocks for unit ~a" (emit-unit-name u)))
    (define unit-blocks
      (for/list ([i (in-range count)])
        (vector-ref blocks (+ offset i))))
    (set! offset (+ offset count))
    (define slice (pcode unit-blocks '()))
    (define alloc
      (allocate-pcode-homes slice
                            #:available-registers available
                            #:forced-slot (emit-unit-forced-slot-pvs u)))
    (define offsets (emit-unit-slot-offsets u))
    (define homes
      (pcode-allocation-home-map
       alloc
       (lambda (pv ordinal)
         (hash-ref offsets pv
                   (lambda ()
                     (error 'rt-prelayout
                            "virtual register ~s spilled without a preplanned frame slot"
                            pv))))))
    (for ([(pv home) (in-hash homes)])
      (when (hash-has-key? all-homes pv)
        (error 'rt-prelayout "duplicate pvreg home for ~s" pv))
      (hash-set! all-homes pv home))
    (set! allocs (cons alloc allocs)))
  (unless (= offset total)
    (error 'rt-prelayout "extra blocks after unit slicing: ~a vs ~a" offset total))
  (values all-homes (reverse allocs)))

(define (lowered-code->program-items lowered)
  (append*
   (for/list ([b (in-list (code-blocks lowered))])
     (append
      (for/list ([path (in-list (block-head b))])
        (cons 'label path))
      (block-items b)))))

(define (make-metadata lir plans)
  ;; Interface consumers only need function/global identities and final frame
  ;; layouts.  Use the extended pre-frame functions so frame-size/slot data
  ;; match the emitted code exactly.
  (define frame-layouts
    (for/hash ([fn (in-vector (lir-program-functions lir))])
      (define plan (hash-ref plans (lir-function-name fn)))
      (values (lir-function-name fn) (pre-frame-plan-frame-layout plan))))
  (rt-prelayout-metadata frame-layouts (lir-program-globals lir)))

(define (compile-rt-lir-prelayout-result lir)
  (unless (lir-program? lir)
    (error 'rt-prelayout "expected lir-program, got ~s" lir))
  (define functions (lir-program-functions lir))
  (define lives
    (for/hash ([fn (in-vector functions)])
      (values (lir-function-name fn) (analyze-liveness fn))))
  (define plans
    (for/hash ([fn (in-vector functions)])
      (define name (lir-function-name fn))
      (values name (build-pre-frame-plan fn (hash-ref lives name) name))))
  (define pp (emit-prelayout-program lir plans))
  (define-values (layout-spec all-data-items) (prelayout-layout-spec pp))
  (define relaxed
    (relax-code target (prelayout-program-code pp) all-data-items
                layout-spec '() #:make-scratch (make-scratch-factory)))
  (define-values (all-homes allocs)
    (slice-relaxed-units relaxed (prelayout-program-units pp)))
  (define lowered (lower-code target relaxed all-homes))
  (check-layout-preserved target relaxed lowered layout-spec '()
                          #:data-items all-data-items)
  (define program-items (lowered-code->program-items lowered))
  (define asm
    (asm-program program-items
                 (prelayout-program-rodata-rich-data pp)
                 (prelayout-program-defined-labels pp)
                 (prelayout-program-rodata-labels pp)
                 (prelayout-program-data-rich-data pp)
                 (prelayout-program-data-labels pp)
                 (prelayout-program-bss-items pp)
                 (prelayout-program-bss-labels pp)
                 (prelayout-program-source-map pp)))
  (values asm (make-metadata lir plans) allocs))

(define (compile-rt-lir-prelayout-asm lir)
  (define-values (asm _metadata _allocs)
    (compile-rt-lir-prelayout-result lir))
  asm)

(define (compile-rt-lir-prelayout-image lir)
  (prelayout-image-bytes (compile-rt-lir-prelayout-asm lir)))
