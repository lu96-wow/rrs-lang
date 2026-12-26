#lang racket/base

;; Scheme + srt merged pcode pipeline -> final metadata/data -> asm-program.
;;
;; Scheme and srt pcode units are merged in final image order BEFORE code-only
;; layout/relaxation.  The shared backend computes pcode liveness, home
;; allocation, final frame facts and lowered code.  Scheme code-desc/gc_info/
;; live_mask are generated only afterwards from those final facts.

(provide compile-scheme-prelayout-asm)

(require racket/list
         racket/vector
         "../../abi/api.rkt"
         "../rv64/layout.rkt"
         "../rv64/target.rkt"
         "../../../compiler/common/api.rkt"
         "../../../compiler/backend/rv64/target.rkt"
         "../../../compiler/backend/rv64/asm.rkt"
         "../../../compiler/backend/rv64/frame.rkt"
         "../../../compiler/backend/rv64/ir.rkt"
         "../../../compiler/backend/rv64/layout.rkt"
         "../../../compiler/backend/rv64/relax.rkt"
         "../../../compiler/backend/rv64/allocate.rkt"
         "../../../compiler/backend/rv64/lower.rkt"
         "../../../compiler/backend/rv64/pipeline.rkt"
         "../../../refs/racket-s-compiler/riscv/riscv-compiler/api.rkt"
         "../../srt/compile.rkt"
         "../../srt/pre-emit.rkt"
         "../../srt/pre-compile.rkt"
         "lir.rkt"
         "liveness.rkt"
         "pre-frame.rkt"
         "pre-emit.rkt")

(define target target-rv64-base)

(define (label-path-normalized l)
  (normalize-path l))

(define (combined-code-layout-spec pp)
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
  ;; Code relaxation depends only on code labels.  Data/metadata layout is
  ;; finalized once, after register allocation, in the final image pass.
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
      (list 'scheme-relax-scratch counter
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

(define (unit-spec kind name code plan)
  (pcode-unit kind name code plan
              (and plan (frame-layout-plan-function-key plan))))

(define (scheme-unit-specs pp)
  (for/list ([u (in-list (scheme-prelayout-program-units pp))])
    (unit-spec (scheme-emit-unit-kind u) (scheme-emit-unit-name u)
               (scheme-emit-unit-code u) (scheme-emit-unit-frame-plan u))))

(define (srt-unit-specs pp)
  (for/list ([u (in-list (srt-prelayout-program-units pp))])
    (unit-spec (srt-emit-unit-kind u) (srt-emit-unit-name u)
               (srt-emit-unit-code u) (srt-emit-unit-frame-plan u))))

;; Convert L5 safepoint live byte offsets into scheme slot indices.
(define (scheme-final-site-live-slots result)
  (for/hash ([(site offsets) (in-hash (pcode-unit-result-safepoint-live-offsets result))])
    (values
     site
     (sort
      (remove-duplicates
       (for/list ([off (in-list offsets)])
         (unless (and (>= off abi-scheme-frame-header-bytes)
                      (zero? (modulo (- off abi-scheme-frame-header-bytes) 8)))
           (error 'scheme-prelayout
                  "safepoint live offset ~a is not a scheme slot offset" off))
         (quotient (- off abi-scheme-frame-header-bytes) 8)))
      <))))

(define (validate-srt-runtime-budgets bundle facts-by-key)
  (define graph (srt-bundle-call-graph bundle))
  (define max-stack (- rv64-runtime-stack-size rv64-runtime-helper-frame-offset))
  (define (final-frame-size name)
    (define facts (hash-ref facts-by-key name
                            (lambda ()
                              (error 'scheme-prelayout
                                     "srt callee ~a missing from merged final frame facts"
                                     name))))
    (frame-facts-frame-size facts))
  (for ([(name helper) (in-hash (srt-bundle-helpers bundle))])
    (define link (srt-helper-link-label helper))
    (define final-fs (final-frame-size link))
    (define budget (srt-call-budget graph final-frame-size link))
    ;; The bundle was built from a standalone srt layout; the merged scheme+srt
    ;; layout must agree on final helper frame facts and budgets.
    (unless (= (srt-helper-frame-size helper) final-fs)
      (error 'scheme-prelayout
             "runtime helper ~a frame size changed across srt merge: bundle ~a, merged ~a"
             name (srt-helper-frame-size helper) final-fs))
    (unless (= (srt-helper-budget helper) budget)
      (error 'scheme-prelayout
             "runtime helper ~a stack budget changed across srt merge: bundle ~a, merged ~a"
             name (srt-helper-budget helper) budget))
    (when (> budget max-stack)
      (error 'scheme-prelayout
             "runtime helper ~a final stack budget ~a exceeds runtime stack capacity ~a"
             name budget max-stack))))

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
  ;; layout/relaxation, then run the shared L4-L6 pipeline once.
  (define all-units
    (append (scheme-unit-specs pp) (srt-unit-specs srt-pp)))
  (define layout-spec (combined-code-layout-spec pp))
  (define pipeline
    (run-pcode-pipeline target all-units layout-spec '()
                        #:make-scratch (make-scratch-factory)))
  (define results-by-name (pcode-pipeline-result-units-by-name pipeline))
  (define facts-by-key (pcode-pipeline-result-frame-facts-by-key pipeline))

  ;; Final srt runtime-stack budgets depend on combined final frame facts.
  (validate-srt-runtime-budgets bundle facts-by-key)

  ;; Scheme GC metadata depends on final slot counts / frame sizes / site homes.
  (define function-metadata
    (for/list ([pair (in-list (scheme-prelayout-program-metadata-functions pp))])
      (define fn (car pair))
      (define plan (cdr pair))
      (define id (sl-function-id fn))
      (define result
        (hash-ref results-by-name id
                  (lambda ()
                    (error 'scheme-prelayout
                           "missing pcode unit result for ~a" id))))
      (define facts (pcode-unit-result-frame-facts result))
      (define fs (frame-facts-frame-size facts))
      (define sc (frame-facts-slot-count facts))
      (scheme-function-metadata
       fn plan fs sc (make-vector sc 'value)
       (scheme-final-site-live-slots result))))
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
  (define srt-descriptors (srt-descriptor-entries srt-pp facts-by-key #:renamed? #t))
  (define combined-rodata-items
    (append fn-rodata-items
            (scheme-prelayout-program-rodata-rich-data pp)
            (srt-prelayout-program-rodata-rich-data srt-pp)
            (append* (for/list ([e (in-list srt-descriptors)]) (cadr e)))))
  (define combined-rodata-labels
    (append fn-rodata-labels
            (scheme-prelayout-program-rodata-labels pp)
            (srt-prelayout-program-rodata-labels srt-pp)
            (for/list ([e (in-list srt-descriptors)]) (list (car e)))))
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
  (asm-program (lowered-code->program-items (pcode-pipeline-result-lowered pipeline))
               combined-rodata-items
               combined-defined
               combined-rodata-labels
               combined-data-items
               combined-data-labels
               combined-bss-items
               combined-bss-labels
               combined-source-map))
