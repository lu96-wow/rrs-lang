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
         srt-prelayout-program-defined-labels*
         srt-descriptor-entries
         srt-call-budget
         srt-prelayout-final-facts)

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
         "../../compiler/backend/rt/frame.rkt"
         "../../compiler/backend/rv64/target.rkt"
         "../../compiler/backend/rv64/frame.rkt"
         "../../compiler/backend/rv64/pipeline.rkt"
         "../../compiler/backend/rv64/asm.rkt"
         "../../compiler/backend/rv64/metadata.rkt"
         "../../compiler/backend/rv64/ir.rkt"
         "../../compiler/backend/rv64/layout.rkt"
         "../../compiler/backend/rv64/relax.rkt"
         "../../compiler/backend/rv64/allocate.rkt"
         "../../compiler/backend/rv64/lower.rkt"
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
      (list 'srt-relax-scratch counter
            (scratch-site-block-index site)
            (scratch-site-item-index site)))
    (set! counter (add1 counter))
    (pvreg id)))

(define (srt-unit-specs pp)
  (for/list ([u (in-list (srt-prelayout-program-units pp))])
    (define plan (srt-emit-unit-frame-plan u))
    (pcode-unit (srt-emit-unit-kind u) (srt-emit-unit-name u)
                (srt-emit-unit-code u) plan
                (and plan (frame-layout-plan-function-key plan)))))

(define (frame-layout-with-size fl size)
  (struct-copy frame-layout fl [size size]))

(define (run-srt-prelayout-pipeline build)
  (define pp (srt-prelayout-build-prelayout-program build))
  (define layout-spec (prelayout-layout-spec pp))
  (define pipeline
    (run-pcode-pipeline target (srt-unit-specs pp) layout-spec '()
                        #:make-scratch (make-scratch-factory)))
  (define facts-by-key (pcode-pipeline-result-frame-facts-by-key pipeline))
  (define final-layouts
    (for/hash ([(name fl) (in-hash (srt-prelayout-program-frame-layouts pp))])
      (define facts (hash-ref facts-by-key name
                              (lambda ()
                                (error 'srt-prelayout
                                       "missing final frame facts for ~a" name))))
      (values name (frame-layout-with-size fl (frame-facts-frame-size facts)))))
  (values pipeline final-layouts))

(define (label-symbol-rename sym)
  (define str (symbol->string sym))
  (define desc-prefix "rt_call_desc_")
  (define desc-len (string-length desc-prefix))
  (cond
    [(and (>= (string-length str) desc-len)
          (string=? (substring str 0 desc-len) desc-prefix))
     (string->symbol
      (string-append "srt_call_desc_"
                     (symbol->string
                      (label-symbol-rename
                       (string->symbol (substring str desc-len))))))]
    [(and (>= (string-length str) 3)
          (string=? (substring str 0 3) "rt_"))
     (string->symbol (string-append "srt_" (substring str 3)))]
    [else sym]))

;; Label-name contexts: symbols and label chains only.  Ordinary strings in
;; rich data are payload, never labels.
;; Path segments preserve their datum type (symbols stay symbols, strings stay
;; strings) so renaming label paths does not change label identity types.
(define (rename-path-segment x)
  (cond
    [(symbol? x) (label-symbol-rename x)]
    [(string? x)
     (define sym (string->symbol x))
     (define r (label-symbol-rename sym))
     (if (eq? r sym) x (symbol->string r))]
    [else x]))

(define (rename-label-path p)
  (cond
    [(list? p) (map rename-label-path p)]
    [(or (symbol? p) (string? p)) (rename-path-segment p)]
    [else p]))

;; Frame-plan / pframe keys / source-map function names are canonical function
;; names and must use one symbol namespace across srt and merged scheme facts.
(define (rename-label-name x)
  (cond
    [(symbol? x) (label-symbol-rename x)]
    [(string? x) (label-symbol-rename (string->symbol x))]
    [else x]))

(define (rename-cont c)
  (and c (rename-label-path c)))

(define (rename-label-entries labels)
  (for/list ([l (in-list labels)]) (rename-label-path l)))

(define (rename-symbol-tree x)
  ;; Rename machine-label symbols inside concrete instruction/data forms,
  ;; keeping strings and non-label payloads untouched.
  (cond
    [(symbol? x) (label-symbol-rename x)]
    [(pair? x) (cons (rename-symbol-tree (car x))
                     (rename-symbol-tree (cdr x)))]
    [(vector? x) (for/vector ([v (in-vector x)]) (rename-symbol-tree v))]
    [else x]))

(define (rename-address-expr x)
  (cond
    [(integer? x) x]
    [(symbol? x) (label-symbol-rename x)]
    [(string? x) x]
    [(pair? x)
     (cons (rename-address-expr (car x))
           (rename-address-expr (cdr x)))]
    [(vector? x) (for/vector ([v (in-vector x)]) (rename-address-expr v))]
    [else x]))

(define (rename-rich-item it)
  (cond
    [(and (pair? it) (eq? (car it) 'label))
     (list 'label (rename-label-path (cadr it)))]
    [(and (pair? it) (eq? (car it) 'b64) (= (length it) 2))
     (list 'b64 (rename-address-expr (cadr it)))]
    [(and (pair? it) (memq (car it) '(b8 b16 b32)))
     it]
    [(and (pair? it) (memq (car it) '(utf-stringz utf-string bytes fill align pad reserve)))
     it]
    [(and (pair? it) (memq (car it) '(+ -)) )
     (rename-address-expr it)]
    [else it]))

(define (rename-pitem it)
  (cond
    [(plabel? it) (plabel (rename-label-path (plabel-path it)))]
    [(palign? it) it]
    [(ppad? it) it]
    [(pinstr? it) (pinstr (rename-symbol-tree (pinstr-item it)))]
    [(phome-load? it) it]
    [(phome-store? it) it]
    [(phome-addr? it) it]
    [(psafepoint? it) it]
    [(pframesize? it)
     (pframesize (rename-label-name (pframesize-key it))
                 (pframesize-reg it))]
    [(pbranch? it)
     (pbranch (pbranch-cond it)
              (rename-symbol-tree (pbranch-rs1 it))
              (rename-symbol-tree (pbranch-rs2 it))
              (rename-label-path (pbranch-target it)))]
    [(pbranch-jal? it)
     (pbranch-jal (pbranch-jal-cond it)
                  (rename-symbol-tree (pbranch-jal-rs1 it))
                  (rename-symbol-tree (pbranch-jal-rs2 it))
                  (rename-label-path (pbranch-jal-target it)))]
    [(pbranch-auipc? it)
     (pbranch-auipc (pbranch-auipc-scratch it)
                    (pbranch-auipc-cond it)
                    (rename-symbol-tree (pbranch-auipc-rs1 it))
                    (rename-symbol-tree (pbranch-auipc-rs2 it))
                    (rename-label-path (pbranch-auipc-target it)))]
    [(pjump? it)
     (pjump (rename-label-path (pjump-target it)))]
    [(pjump-auipc? it)
     (pjump-auipc (rename-symbol-tree (pjump-auipc-base it))
                  (rename-label-path (pjump-auipc-target it)))]
    [(pjump-indirect? it)
     (pjump-indirect (rename-symbol-tree (pjump-indirect-reg it))
                     (rename-cont (pjump-indirect-cont it)))]
    [(pcall? it)
     (pcall (rename-label-path (pcall-target it))
            (rename-cont (pcall-cont it)))]
    [(pcall-auipc? it)
     (pcall-auipc (rename-symbol-tree (pcall-auipc-base it))
                  (rename-label-path (pcall-auipc-target it))
                  (rename-cont (pcall-auipc-cont it)))]
    [(pcall-indirect? it)
     (pcall-indirect (rename-symbol-tree (pcall-indirect-reg it))
                     (rename-cont (pcall-indirect-cont it)))]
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
  (define a (source-map-entry-anchor e))
  (source-map-entry
   (cond [(symbol? a) (label-symbol-rename a)]
         [(list? a) (rename-label-path a)]
         [else a])
   (let ([f (source-map-entry-function e)])
     (and f (rename-label-name f)))
   (source-map-entry-block e)
   (source-map-entry-item e)
   (source-map-entry-loc e)))

(define (rename-frame-layout fl)
  (struct-copy frame-layout fl
               [name (rename-label-name (frame-layout-name fl))]))

(define (rename-frame-layouts layouts)
  (for/hash ([(k fl) (in-hash layouts)])
    (values (rename-label-name k) (rename-frame-layout fl))))

(define (rename-srt-prelayout-for-scheme pp fn-aliases gl-aliases)
  (define table (alias-table fn-aliases))
  (define units
    (for/list ([u (in-list (srt-prelayout-program-units pp))])
      (define src-code (srt-emit-unit-code u))
      (define code1
        (pcode
         (for/list ([b (in-list (pcode-blocks src-code))])
           (pblock (for/list ([lbl (in-list (pblock-labels b))])
                     (rename-label-path lbl))
                   (for/list ([it (in-list (pblock-items b))])
                     (rename-pitem it))))
         (pcode-falls src-code)))
      (define code2 (inject-aliases-into-code code1 table))
      (define plan (srt-emit-unit-frame-plan u))
      (define renamed-plan
        (and plan
             (struct-copy frame-layout-plan plan
                          [function-key (rename-label-name
                                         (frame-layout-plan-function-key plan))]
                          [fn-key (rename-label-name
                                   (frame-layout-plan-fn-key plan))])))
      (srt-emit-unit (srt-emit-unit-kind u)
                     (rename-label-name (srt-emit-unit-name u))
                     code2
                     renamed-plan)))
  (define code
    (pcode
     (append* (for/list ([u (in-list units)]) (pcode-blocks (srt-emit-unit-code u))))
     '()))
  (define defined-labels
    (rename-label-entries (srt-prelayout-program-defined-labels pp)))
  (define renamed-source-map
    (for/vector ([e (in-vector (srt-prelayout-program-source-map pp))])
      (rename-source-map-entry e)))
  (define renamed-rodata-items
    (for/list ([it (in-list (srt-prelayout-program-rodata-rich-data pp))])
      (rename-rich-item it)))
  (define renamed-data-items
    (for/list ([it (in-list (srt-prelayout-program-data-rich-data pp))])
      (rename-rich-item it)))
  (define renamed-bss-items
    (for/list ([it (in-list (srt-prelayout-program-bss-items pp))])
      (rename-rich-item it)))
  (srt-prelayout-program
   units code
   (rename-frame-layouts (srt-prelayout-program-frame-layouts pp))
   renamed-rodata-items
   defined-labels
   (rename-label-entries (srt-prelayout-program-rodata-labels pp))
   renamed-data-items
   (rename-label-entries (srt-prelayout-program-data-labels pp))
   (insert-bss-aliases renamed-bss-items gl-aliases)
   (append (for/list ([p (in-list gl-aliases)])
             (list (car p)))
           (rename-label-entries (srt-prelayout-program-bss-labels pp)))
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

(define (srt-descriptor-entries pp facts-by-key
                                #:renamed? [renamed? #f])
  (define layouts (srt-prelayout-program-frame-layouts pp))
  (for/list ([u (in-list (srt-prelayout-program-units pp))]
             #:when (eq? (srt-emit-unit-kind u) 'function))
    (define name (srt-emit-unit-name u))
    (define fl (hash-ref layouts name
                         (lambda ()
                           (error 'srt-prelayout
                                  "missing original frame layout for ~a" name))))
    (define facts (hash-ref facts-by-key name
                            (lambda ()
                              (error 'srt-prelayout
                                     "missing final frame facts for ~a" name))))
    (define final-fl (frame-layout-with-size fl (frame-facts-frame-size facts)))
    (define desc0 (call-desc-label name))
    (define desc (if renamed? (label-symbol-rename desc0) desc0))
    (define (replace-sym x from to)
      (cond
        [(eq? x from) to]
        [(pair? x) (cons (replace-sym (car x) from to)
                         (replace-sym (cdr x) from to))]
        [(vector? x) (for/vector ([v (in-vector x)]) (replace-sym v from to))]
        [else x]))
    (define items0 (call-desc-rich-items name name final-fl))
    (define items
      (if renamed?
          (for/list ([it (in-list items0)]) (replace-sym it desc0 desc))
          items0))
    (list desc items)))

(define (srt-prelayout-final-facts build)
  (define-values (pipeline final-layouts) (run-srt-prelayout-pipeline build))
  (values pipeline final-layouts))

;; Static call-chain frame budget for srt helpers.  GRAPH maps renamed
;; function labels to renamed callee labels; FRAME-SIZE-OF is either a hash
;; keyed by label or a procedure accepting a label.
(define (srt-call-budget graph frame-size-of root)
  (define (frame-size name)
    (cond
      [(procedure? frame-size-of) (frame-size-of name)]
      [else
       (hash-ref frame-size-of name
                 (lambda ()
                   (error 'srt-prelayout
                          "srt callee ~a missing from final frame facts"
                          name)))]))
  (define (dfs name path)
    (when (memq name path)
      (error 'srt-prelayout "srt helper call graph cycle at ~a" name))
    (define fs (frame-size name))
    (define callees (hash-ref graph name '()))
    (+ fs
       (for/fold ([m 0]) ([c (in-list callees)])
         (max m (dfs c (cons name path))))))
  (dfs root '()))

(define (srt-assemble-program pipeline pp)
  (define facts-by-key (pcode-pipeline-result-frame-facts-by-key pipeline))
  (define descriptor-entries (srt-descriptor-entries pp facts-by-key))
  (define-values (rodata-rich-data rodata-labels)
    (append-section-start
     'rt_rodata_start
     (srt-prelayout-program-rodata-rich-data pp)
     (srt-prelayout-program-rodata-labels pp)
     (append* (for/list ([e (in-list descriptor-entries)]) (cadr e)))
     (for/list ([e (in-list descriptor-entries)]) (list (car e)))))
  (values
   (asm-program (lowered-code->program-items
                 (pcode-pipeline-result-lowered pipeline))
                rodata-rich-data
                (srt-prelayout-program-defined-labels pp)
                rodata-labels
                (srt-prelayout-program-data-rich-data pp)
                (srt-prelayout-program-data-labels pp)
                (srt-prelayout-program-bss-items pp)
                (srt-prelayout-program-bss-labels pp)
                (srt-prelayout-program-source-map pp))
   facts-by-key))

(define (finalize-srt-prelayout build)
  (define-values (pipeline _final-layouts) (run-srt-prelayout-pipeline build))
  (define pp (srt-prelayout-build-prelayout-program build))
  (define-values (asm _facts) (srt-assemble-program pipeline pp))
  asm)

(define (compile-srt-typed-prelayout-result typed declared)
  (define build (prepare-srt-typed-prelayout typed declared))
  (define-values (pipeline final-layouts) (run-srt-prelayout-pipeline build))
  (define pp (srt-prelayout-build-prelayout-program build))
  (define-values (asm _facts) (srt-assemble-program pipeline pp))
  (values asm (srt-prelayout-build-lir build) final-layouts))
