#lang racket/base

;; rt backend orchestration (shared L4-L6 pcode pipeline).
;;
;;   optimized LIR
;;     -> L2 original frame plans (no preallocated vreg homes)
;;     -> L3 pre-emitter (fixed-size pcode + explicit pcall barriers)
;;     -> shared pipeline: code-only layout/relax -> pcode liveness/home
;;        allocation -> final frame facts -> lower
;;     -> L7 descriptors from final frame facts + asm/image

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
         "../rt/frame.rkt"
         "../rt/liveness.rkt"
         "asm.rkt"
         "target.rkt"
         "../../../refs/racket-s-compiler/riscv/riscv-compiler/api.rkt"
         "frame.rkt"
         "ir.rkt"
         "layout.rkt"
         "relax.rkt"
         "allocate.rkt"
         "lower.rkt"
         "pipeline.rkt"
         "rt-frame.rkt"
         "rt-emit.rkt"
         "metadata.rkt"
         "image.rkt")

(define target target-rv64-base)

(struct rt-prelayout-metadata
  (frame-layouts globals)
  #:transparent)

(define (as-name x)
  (cond [(symbol? x) x]
        [(string? x) (string->symbol x)]
        [else (format "~a" x)]))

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
  ;; Code-only layout: data/metadata are laid out once in the final image pass.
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
    (place c ,code-anchor)))

(define (make-scratch-factory)
  (define counter 0)
  (lambda (site)
    (define id
      (list 'relax-scratch counter
            (scratch-site-block-index site)
            (scratch-site-item-index site)))
    (set! counter (add1 counter))
    (pvreg id)))

(define (lowered-code->program-items lowered)
  (append*
   (for/list ([b (in-list (code-blocks lowered))])
     (append
      (for/list ([path (in-list (block-head b))])
        (cons 'label path))
      (block-items b)))))

(define (frame-layout-with-size fl size)
  (struct-copy frame-layout fl [size size]))

(define (make-unit-specs pp)
  (for/list ([u (in-list (prelayout-program-units pp))])
    (define plan (emit-unit-frame-plan u))
    (pcode-unit (emit-unit-kind u) (emit-unit-name u)
                (emit-unit-code u) plan
                (and plan (frame-layout-plan-function-key plan)))))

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
  (define layout-spec (prelayout-layout-spec pp))
  (define pipeline
    (run-pcode-pipeline target (make-unit-specs pp) layout-spec '()
                        #:make-scratch (make-scratch-factory)))
  (define facts-by-key (pcode-pipeline-result-frame-facts-by-key pipeline))

  ;; Final frame layouts for interface/metadata and descriptors: original slot
  ;; offsets are unchanged, only final frame size comes from L5 facts.
  (define final-layouts
    (for/hash ([fn (in-vector functions)])
      (define name (lir-function-name fn))
      (define plan (hash-ref plans name))
      (define facts (hash-ref facts-by-key name))
      (values name (frame-layout-with-size
                    (pre-frame-plan-frame-layout plan)
                    (frame-facts-frame-size facts)))))
  (define descriptor-entries
    (for/list ([fn (in-vector functions)])
      (define name (lir-function-name fn))
      (list (call-desc-label name)
            (call-desc-rich-items name name (hash-ref final-layouts name)))))
  (define-values (rodata-rich-data rodata-labels)
    (append-section-start
     'rt_rodata_start
     (prelayout-program-rodata-rich-data pp)
     (prelayout-program-rodata-labels pp)
     (append* (for/list ([e (in-list descriptor-entries)]) (cadr e)))
     (for/list ([e (in-list descriptor-entries)]) (list (car e)))))
  (define asm
    (asm-program (lowered-code->program-items (pcode-pipeline-result-lowered pipeline))
                 rodata-rich-data
                 (prelayout-program-defined-labels pp)
                 rodata-labels
                 (prelayout-program-data-rich-data pp)
                 (prelayout-program-data-labels pp)
                 (prelayout-program-bss-items pp)
                 (prelayout-program-bss-labels pp)
                 (prelayout-program-source-map pp)))
  (define metadata
    (rt-prelayout-metadata final-layouts (lir-program-globals lir)))
  (define allocs
    (for/list ([r (in-list (pcode-pipeline-result-unit-results pipeline))])
      (pcode-unit-result-allocation r)))
  (values asm metadata allocs))

(define (compile-rt-lir-prelayout-asm lir)
  (define-values (asm _metadata _allocs)
    (compile-rt-lir-prelayout-result lir))
  asm)

(define (compile-rt-lir-prelayout-image lir)
  (rv64-image-bytes (compile-rt-lir-prelayout-asm lir)))
