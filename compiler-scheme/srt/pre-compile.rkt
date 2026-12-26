#lang racket/base

;; Pre-RA layout/relax/home-allocation pipeline for srt.
;;
;; Input is typed/declared srt frontend output (same raw rt typed AST used by
;; the rest of srt), lowered to LIR and compiled with srt's 24B frame layout.

(provide (struct-out srt-prelayout-build)
         prepare-srt-typed-prelayout
         finalize-srt-prelayout
         compile-srt-typed-prelayout-result
         rename-srt-prelayout-for-scheme
         srt-prelayout-program-defined-labels*)

(require racket/list
         racket/vector
         "../../compiler/abi/api.rkt"
         "../../compiler/common/api.rkt"
         "../../compiler/common/diagnostics.rkt"
         "../../compiler/lang/rt/storage.rkt"
         "../../compiler/lang/rt/lower.rkt"
         "../../compiler/backend/rt/ir.rkt"
         "../../compiler/backend/rt/verify.rkt"
         "../../compiler/backend/rt/optimize.rkt"
         "../../compiler/backend/rt/liveness.rkt"
         "../../compiler/backend/rv64/target.rkt"
         "../../compiler/backend/rv64/asm.rkt"
         "../../compiler/backend/rv64/metadata.rkt"
         "../../compiler/backend/rv64-prelayout/ir.rkt"
         "../../compiler/backend/rv64-prelayout/layout.rkt"
         "../../compiler/backend/rv64-prelayout/relax.rkt"
         "../../compiler/backend/rv64-prelayout/allocate.rkt"
         "../../compiler/backend/rv64-prelayout/lower.rkt"
         "../../refs/racket-s-compiler/riscv/riscv-compiler/api.rkt"
         "pre-frame.rkt"
         "pre-emit.rkt")

(struct srt-prelayout-build
  (prelayout-program lir frame-layouts)
  #:transparent)

(define target target-rv64-base)

(define (raise-if-diags who diags)
  (when (pair? diags)
    (raise-diagnostics! diags)))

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
  (define labels (srt-prelayout-program-defined-labels pp))
  (unless (pair? labels)
    (error 'srt-prelayout "srt program has no code labels"))
  (define code-anchor (normalize-path (car labels)))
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
      ,@(place-clause 'rodata (srt-prelayout-program-rodata-labels pp))
      ,@(place-clause 'data (srt-prelayout-program-data-labels pp))
      ,@(place-clause 'bss (srt-prelayout-program-bss-labels pp))))
  (define all-data-items
    (append (expand-data (srt-prelayout-program-rodata-rich-data pp))
            (expand-data (srt-prelayout-program-data-rich-data pp))
            (srt-prelayout-program-bss-items pp)))
  (values spec all-data-items))

(define (make-scratch-factory)
  (define counter 0)
  (lambda (site)
    (define id
      (list 'srt-relax-scratch counter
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
    (define count (length (pcode-blocks (srt-emit-unit-code u))))
    (when (> (+ offset count) total)
      (error 'srt-prelayout "relaxed code lost blocks for unit ~a" (srt-emit-unit-name u)))
    (define unit-blocks
      (for/list ([i (in-range count)])
        (vector-ref blocks (+ offset i))))
    (set! offset (+ offset count))
    (define slice (pcode unit-blocks '()))
    (define alloc
      (allocate-pcode-homes slice
                            #:available-registers available
                            #:forced-slot (srt-emit-unit-forced-slot-pvs u)))
    (define offsets (srt-emit-unit-slot-offsets u))
    (define homes
      (pcode-allocation-home-map
       alloc
       (lambda (pv ordinal)
         (hash-ref offsets pv
                   (lambda ()
                     (error 'srt-prelayout
                            "virtual register ~s spilled without a preplanned frame slot"
                            pv))))))
    (for ([(pv home) (in-hash homes)])
      (when (hash-has-key? all-homes pv)
        (error 'srt-prelayout "duplicate pvreg home for ~s" pv))
      (hash-set! all-homes pv home))
    (set! allocs (cons alloc allocs)))
  (unless (= offset total)
    (error 'srt-prelayout "extra blocks after unit slicing: ~a vs ~a" offset total))
  (values all-homes (reverse allocs)))

(define (label-symbol-rename sym)
  (define str (symbol->string sym))
  (if (and (>= (string-length str) 3)
           (string=? (substring str 0 3) "rt_"))
      (string->symbol (string-append "srt_" (substring str 3)))
      sym))

(define (rename-label-data x)
  (cond
    [(symbol? x) (label-symbol-rename x)]
    [(string? x)
     (define sym (string->symbol x))
     (define r (label-symbol-rename sym))
     (if (eq? r sym) x (symbol->string r))]
    [(pair? x) (cons (rename-label-data (car x))
                     (rename-label-data (cdr x)))]
    [(vector? x)
     (for/vector ([v (in-vector x)]) (rename-label-data v))]
    [else x]))

(define (rename-path p) (rename-label-data p))

(define (rename-pitem it)
  (cond
    [(plabel? it) (plabel (rename-path (plabel-path it)))]
    [(palign? it) it]
    [(ppad? it) it]
    [(pinstr? it) (pinstr (rename-label-data (pinstr-item it)))]
    [(phome-load? it) it]
    [(phome-store? it) it]
    [(pframesize? it) it]
    [(pbranch? it)
     (pbranch (pbranch-cond it)
              (rename-label-data (pbranch-rs1 it))
              (rename-label-data (pbranch-rs2 it))
              (rename-path (pbranch-target it)))]
    [(pbranch-jal? it)
     (pbranch-jal (pbranch-jal-cond it)
                  (rename-label-data (pbranch-jal-rs1 it))
                  (rename-label-data (pbranch-jal-rs2 it))
                  (rename-path (pbranch-jal-target it)))]
    [(pbranch-auipc? it)
     (pbranch-auipc (pbranch-auipc-scratch it)
                    (pbranch-auipc-cond it)
                    (rename-label-data (pbranch-auipc-rs1 it))
                    (rename-label-data (pbranch-auipc-rs2 it))
                    (rename-path (pbranch-auipc-target it)))]
    [(pjal? it)
     (pjal (rename-label-data (pjal-link it))
           (rename-path (pjal-target it)))]
    [(pjump-auipc? it)
     (pjump-auipc (rename-label-data (pjump-auipc-link it))
                  (pjump-auipc-base it)
                  (rename-path (pjump-auipc-target it)))]
    [else (error 'srt-prelayout "unknown pitem in rename: ~s" it)]))

(define (alias-table fn-aliases)
  ;; target path symbol -> list of alias source symbols (order preserved)
  (define h (make-hash))
  (for ([p (in-list fn-aliases)])
    (define src (car p))
    (define target (cdr p))
    (hash-update! h target (lambda (xs) (append xs (list src))) '()))
  h)

(define (aliases-for-path path table)
  (and (= (length path) 1)
       (let ([sym (car path)])
         (if (symbol? sym) (hash-ref table sym #f) #f))))

(define (inject-aliases-into-code code table)
  (define blocks
    (for/list ([b (in-list (pcode-blocks code))])
      (define heads
        (append*
         (for/list ([lbl (in-list (pblock-labels b))])
           (define als (aliases-for-path lbl table))
           (if als
               (append (for/list ([a (in-list als)]) (list a)) (list lbl))
               (list lbl)))))
      (define items
        (append*
         (for/list ([it (in-list (pblock-items b))])
           (if (plabel? it)
               (let ([als (aliases-for-path (plabel-path it) table)])
                 (if als
                     (append (for/list ([a (in-list als)])
                               (plabel (list a)))
                             (list it))
                     (list it)))
               (list it)))))
      (pblock heads items)))
  (pcode blocks (pcode-falls code)))

(define (insert-bss-aliases items gl-aliases)
  (define table
    (for/hash ([p (in-list gl-aliases)])
      (values (cdr p) (car p))))
  (define out '())
  (for ([it (in-list items)])
    (define target
      (and (pair? it) (eq? (car it) 'label)
           (let ([v (cadr it)])
             (cond [(symbol? v) v]
                   [(and (list? v) (pair? v) (null? (cdr v))) (car v)]
                   [else #f]))))
    (when target
      (define src (hash-ref table target #f))
      (when src
        (set! out (cons (list 'label src) out))))
    (set! out (cons it out)))
  (reverse out))

(define (rename-source-map-entry e)
  (source-map-entry (rename-label-data (source-map-entry-anchor e))
                    (let ([f (source-map-entry-function e)])
                      (and f (rename-label-data f)))
                    (source-map-entry-block e)
                    (source-map-entry-item e)
                    (source-map-entry-loc e)))

(define (rename-srt-prelayout-for-scheme pp fn-aliases gl-aliases)
  (define table (alias-table fn-aliases))
  (define units
    (for/list ([u (in-list (srt-prelayout-program-units pp))])
      (define code0 (rename-label-data (srt-emit-unit-code u)))
      ;; rename-label-data does not walk pcode structs; run pitem rename.
      (define code1
        (pcode
         (for/list ([b (in-list (pcode-blocks code0))])
           (pblock (rename-label-data (pblock-labels b))
                   (for/list ([it (in-list (pblock-items b))])
                     (rename-pitem it))))
         (pcode-falls code0)))
      (define code2 (inject-aliases-into-code code1 table))
      (srt-emit-unit (srt-emit-unit-kind u)
                     (rename-label-data (srt-emit-unit-name u))
                     code2
                     (srt-emit-unit-forced-slot-pvs u)
                     (srt-emit-unit-slot-offsets u))))
  (define code
    (pcode
     (append* (for/list ([u (in-list units)]) (pcode-blocks (srt-emit-unit-code u))))
     '()))
  (define defined-labels
    (rename-label-data (srt-prelayout-program-defined-labels pp)))
  (define renamed-source-map
    (for/vector ([e (in-vector (srt-prelayout-program-source-map pp))])
      (rename-source-map-entry e)))
  (srt-prelayout-program
   units code
   (rename-label-data (srt-prelayout-program-frame-layouts pp))
   (rename-label-data (srt-prelayout-program-rodata-rich-data pp))
   defined-labels
   (rename-label-data (srt-prelayout-program-rodata-labels pp))
   (rename-label-data (srt-prelayout-program-data-rich-data pp))
   (rename-label-data (srt-prelayout-program-data-labels pp))
   (insert-bss-aliases (rename-label-data (srt-prelayout-program-bss-items pp))
                       gl-aliases)
   (append (for/list ([p (in-list gl-aliases)])
             (list (rename-label-data (car p))))
           (rename-label-data (srt-prelayout-program-bss-labels pp)))
   renamed-source-map))

(define (srt-prelayout-program-defined-labels* pp)
  (srt-prelayout-program-defined-labels pp))

(define (lowered-code->program-items lowered)
  (append*
   (for/list ([b (in-list (code-blocks lowered))])
     (append
      (for/list ([path (in-list (block-head b))])
        (cons 'label path))
      (block-items b)))))

(define (prepare-srt-typed-prelayout typed declared)
  (define-values (storage sdiags) (compute-storage-plan typed declared))
  (raise-if-diags 'srt-storage sdiags)
  (define-values (lir0 ldiags) (lower-rt-program typed declared storage))
  (raise-if-diags 'srt-lower ldiags)
  (define-values (verified vdiags) (verify-lir-program lir0))
  (raise-if-diags 'srt-verify vdiags)
  (define lir (optimize-lir-program verified))
  (define-values (verified2 v2diags) (verify-lir-program lir))
  (raise-if-diags 'srt-verify-optimized v2diags)
  (define functions (lir-program-functions verified2))
  (define lives
    (for/hash ([fn (in-vector functions)])
      (values (lir-function-name fn) (analyze-liveness fn))))
  (define plans
    (for/hash ([fn (in-vector functions)])
      (define name (lir-function-name fn))
      (values name
              (build-srt-pre-frame-plan fn (hash-ref lives name) name))))
  (define pp (emit-srt-prelayout-program verified2 plans))
  (srt-prelayout-build pp verified2
                       (srt-prelayout-program-frame-layouts pp)))

(define (finalize-srt-prelayout build)
  (define pp (srt-prelayout-build-prelayout-program build))
  (define-values (layout-spec all-data-items) (prelayout-layout-spec pp))
  (define relaxed
    (relax-code target (srt-prelayout-program-code pp) all-data-items
                layout-spec '() #:make-scratch (make-scratch-factory)))
  (define-values (all-homes _allocs)
    (slice-relaxed-units relaxed (srt-prelayout-program-units pp)))
  (define lowered (lower-code target relaxed all-homes))
  (check-layout-preserved target relaxed lowered layout-spec '()
                          #:data-items all-data-items)
  (asm-program (lowered-code->program-items lowered)
               (srt-prelayout-program-rodata-rich-data pp)
               (srt-prelayout-program-defined-labels pp)
               (srt-prelayout-program-rodata-labels pp)
               (srt-prelayout-program-data-rich-data pp)
               (srt-prelayout-program-data-labels pp)
               (srt-prelayout-program-bss-items pp)
               (srt-prelayout-program-bss-labels pp)
               (srt-prelayout-program-source-map pp)))

(define (compile-srt-typed-prelayout-result typed declared)
  (define build (prepare-srt-typed-prelayout typed declared))
  (values (finalize-srt-prelayout build)
          (srt-prelayout-build-lir build)
          (srt-prelayout-build-frame-layouts build)))
