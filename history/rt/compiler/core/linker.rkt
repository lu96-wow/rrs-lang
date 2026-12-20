#lang racket/base

;; Deterministic section-table linker for independent world artifacts.
;;
;; Input is a list of `world-artifact`s (see world.rkt).  Each artifact carries
;; independent sections whose labels/items are still symbolic.  The linker:
;;   1. validates section names and lays out one section table in input order;
;;   2. concatenates code sections (which must precede data sections), relaxes
;;      control transfers once over the combined code stream, and records each
;;      code section's measured size from its anchor label;
;;   3. materializes data sections with an explicit section-start label so every
;;      data run can be placed deterministically;
;;   4. asks the RISC-V backend layout/encode flow for a multi-segment image.
;;
;; Code sections are laid out with their declared align and section-aware
;; relaxation (`relax-code-sections`), so alignment padding between code
;; sections is included in control-transfer distance calculations.  Data
;; sections are placed after code in declared order; each has its own segment
;; start/size.
;;
;; Everything before the upstream backend call is printable s-exp data.

(provide link-sections
         link-world-artifacts
         validate-world-links
         materialize-artifact-anchors
         section-table)

(require racket/list
         "../common/sexp.rkt"
         "asm.rkt"
         "asm-upstream.rkt"
         "relax.rkt"
         "world.rkt"
         "link-contract.rkt"
         "image.rkt"
         "riscv-api.rkt")

(define (align-up n a)
  (if (zero? a) n (* a (quotient (+ n (sub1 a)) a))))

(define (section-start-label name)
  (string->symbol (format "~a-start" name)))

(define (final-label? it label)
  (and (asm-label? it)
       (equal? (asm-label-name it) label)))

;; Validate the section table shape and the deterministic layout rule that all
;; code sections precede data/hole sections.
(define (prepare-sections sections)
  (for ([s (in-list sections)])
    (unless (section? s)
      (raise-arguments-error 'linker "bad section in section table"
                             "section" s)))
  (define names (map section-name sections))
  (unless (= (length names) (length (remove-duplicates names)))
    (raise-arguments-error 'linker "duplicate section name"
                           "sections" names))
  (define seen-data? #f)
  (for ([s (in-list sections)])
    (case (section-kind s)
      [(code)
       (when seen-data?
         (raise-arguments-error 'linker
                                "code section must precede data sections"
                                "section" (section-name s)))]
      [(data hole) (set! seen-data? #t)]))
  sections)

;; Return the printable section table:
;;   ((name kind align size) ...)
(define (section-table sections)
  (define prepared (prepare-sections sections))
  (for/list ([s (in-list prepared)])
    (define items (section-items s))
    (define size
      (case (section-kind s)
        [(code) (asm-items-size items)]
        [(data hole) (data-items-size items)]))
    (list (section-name s) (section-kind s) (section-align s) size)))

(define (prepare-code-sections sections)
  (for/list ([s (in-list sections)])
    (define items (section-items s))
    (unless (and (pair? items) (asm-label? (car items)))
      (raise-arguments-error 'linker
                             "code section must start with a label"
                             "section" (section-name s)))
    (define anchor (car items))
    (list s anchor items)))

;; Section-aware code layout: each code section contributes (align items) to
;; `relax-code-sections`; returned chunks keep the same section order and have
;; already been rewritten with selected short/long control forms.
(define (relaxed-code-chunks prepared-code)
  (define sections
    (for/list ([p (in-list prepared-code)])
      (list (section-align (car p)) (caddr p))))
  (define-values (chunks _info) (relax-code-sections sections))
  chunks)

(define (hole-item->upstream it)
  (cond
    [(data-label? it) (asm-label->upstream it)]
    [(align-item? it) (list 'align (cadr it))]
    [(reserve-item? it) (list 'reserve (cadr it))]
    [else
     (raise-arguments-error 'linker
                            "hole section only supports label/align/reserve"
                            "item" it)]))

(define (prepare-data-sections sections)
  (for/list ([s (in-list sections)])
    (define name (section-name s))
    (define kind (section-kind s))
    ;; Always prepend a synthetic section-start label so leading alignment
    ;; belongs to a labeled run that can be placed in this section.
    ;; The trailing zero-length byte item prevents the next section's first
    ;; label from merging into this section's final label-only run.
    (define items*
      (append (list (asm-label (section-start-label name)))
              (section-items s)
              (list (list 'bytes #""))))
    (define labels
      (for/list ([it (in-list items*)] #:when (asm-label? it))
        (asm-label-chain (asm-label-name it))))
    (define size (data-items-size items*))
    (define upstream
      (map (if (eq? kind 'hole) hole-item->upstream data-item->upstream)
           items*))
    (list s items* labels size upstream)))

(define (code-segment-decl s size)
  (list 'segment
        (list 'name (section-name s))
        (list 'kind 'code)
        (list 'size size)
        (list 'align (section-align s))))

(define (data-segment-decl s size)
  (list 'segment
        (list 'name (section-name s))
        (list 'kind (section-kind s))
        (list 'size size)
        (list 'align (section-align s))))

(define (link-sections sections
                       #:base [base default-image-base]
                       #:entry-label [entry-label 'boot])
  (define prepared (prepare-sections sections))
  (define code-sections
    (for/list ([s (in-list prepared)] #:when (eq? (section-kind s) 'code)) s))
  (define data-sections
    (for/list ([s (in-list prepared)] #:when (not (eq? (section-kind s) 'code)))
      s))
  (unless (pair? code-sections)
    (raise-arguments-error 'linker "image has no code section"))
  (define prepared-code (prepare-code-sections code-sections))
  (define code-chunks (relaxed-code-chunks prepared-code))
  (define code-sizes (map asm-items-size code-chunks))
  (define prepared-data (prepare-data-sections data-sections))
  (define program-items
    (asm-items->program-items (append* code-chunks)))
  (define code (blockify program-items))
  (define upstream-data (append* (map (lambda (p) (list-ref p 4)) prepared-data)))
  (define segments
    (append
     (for/list ([s (in-list code-sections)] [size (in-list code-sizes)])
       (code-segment-decl s size))
     (for/list ([p (in-list prepared-data)])
       (data-segment-decl (car p) (list-ref p 3)))))
  (define code-places
    (for/list ([s (in-list code-sections)] [chunk (in-list code-chunks)])
      (define anchor (findf asm-label? chunk))
      (unless anchor
        (raise-arguments-error 'linker "relaxed code chunk has no label"
                               "section" (section-name s)))
      (cons 'place
            (cons (section-name s)
                  (list (asm-label-chain (asm-label-name anchor)))))))
  (define data-places
    (for/list ([p (in-list prepared-data)])
      (cons 'place (cons (section-name (car p)) (caddr p)))))
  (define layout-spec
    (append (list (list 'origin base)
                  (cons 'segments segments))
            code-places
            data-places))
  (define build
    (riscv-compile
     (list (cons 'code code)
           (cons 'data-items upstream-data)
           (cons 'layout-spec layout-spec))))
  (build->image build base entry-label))

(define (chain-key chain) (format "~s" chain))

(define (section-labels s)
  (for/list ([it (in-list (section-items s))] #:when (asm-label? it))
    (link-label->chain (asm-label-name it))))

(define (item-ref-chains it)
  (cond
    [(asm-label? it) '()]
    [(asm-insn? it)
     (append* (map operand-ref-chains (asm-insn-operands it)))]
    [(and (pair? it) (eq? (car it) 'value) (= 3 (length it)))
     (datum-ref-chains (caddr it))]
    [else '()]))

(define (operand-ref-chains x)
  (cond
    [(asm-sym? x) (list (link-label->chain (asm-sym-label x)))]
    [(pair? x) (append* (map operand-ref-chains x))]
    [else '()]))

(define (datum-ref-chains x)
  (cond
    [(asm-sym? x) (list (link-label->chain (asm-sym-label x)))]
    [(and (pair? x) (eq? (car x) '-) (= 3 (length x)))
     (append (datum-ref-chains (cadr x)) (datum-ref-chains (caddr x)))]
    [(link-label? x) (list (link-label->chain x))]
    [else '()]))

(define (artifact-local-labels a)
  (append* (map section-labels (world-artifact-sections a))))

(define (artifact-anchor-symbols a)
  (for/list ([e (in-list (world-artifact-exports a))]
             #:when (eq? (export-kind e) 'section-anchor))
    (link-label->chain (export-symbol e))))

(define (anchor-exports-for a)
  (for/list ([e (in-list (world-artifact-exports a))]
             #:when (eq? (export-kind e) 'section-anchor))
    e))

(define (materialize-anchor-section s anchors)
  (define name (section-name s))
  (define mine (filter (lambda (e) (eq? (export-section e) name)) anchors))
  (cond
    [(null? mine) s]
    [else
     (define starts (for/list ([e (in-list mine)]
                               #:when (eq? (export-position e) 'start))
                      (export-symbol e)))
     (define ends (for/list ([e (in-list mine)]
                             #:when (eq? (export-position e) 'end))
                    (export-symbol e)))
     (define items (section-items s))
     (define items*
       (case (section-kind s)
         [(code)
          (unless (and (pair? items) (asm-label? (car items)))
            (raise-arguments-error 'linker
                                   "code section must start with a label for anchor export"
                                   "section" name))
          (append (list (car items))
                  (map asm-label starts)
                  (cdr items)
                  (map asm-label ends))]
         [else
          (append (map asm-label starts) items (map asm-label ends))]))
     (make-section name (section-kind s) (section-align s) items*)]))

(define (materialize-artifact-anchors a)
  (define anchors (anchor-exports-for a))
  (if (null? anchors)
      a
      (make-world-artifact
       (world-artifact-world a)
       (for/list ([s (in-list (world-artifact-sections a))])
         (materialize-anchor-section s anchors))
       (world-artifact-exports a)
       (world-artifact-imports a))))

(define (entry-kind-shape-equal? imp exp)
  (case (export-kind exp)
    [(code)
     (and (eq? (import-kind imp) 'code)
          (code-abi? (import-abi imp))
          (code-abi? (export-abi exp))
          (code-abi-equal? (import-abi imp) (export-abi exp)))]
    [(data)
     (and (eq? (import-kind imp) 'data)
          (= (import-size imp) (export-size exp))
          (= (import-align imp) (export-align exp)))]
    [(section-anchor)
     (and (eq? (import-kind imp) 'section-anchor)
          (eq? (import-section imp) (export-section exp))
          (eq? (import-position imp) (export-position exp)))]
    [else #f]))

(define (validate-world-links artifacts)
  (for ([w (in-list artifacts)]) (validate-world-artifact w))
  ;; Artifact world labels are the composition unit; duplicates make imports
  ;; and L3 refs ambiguous.
  (define artifact-worlds (map world-artifact-world artifacts))
  (unless (= (length artifact-worlds) (length (remove-duplicates artifact-worlds)))
    (raise-arguments-error 'linker "duplicate world label across artifacts"
                           "worlds" artifact-worlds))
  ;; Local labels are global in the linked image: duplicate local definitions
  ;; are rejected before anchor materialization can introduce another conflict.
  (define all-local-keys
    (append*
     (for/list ([a (in-list artifacts)])
       (for/list ([c (in-list (artifact-local-labels a))])
         (chain-key c)))))
  (unless (= (length all-local-keys)
             (length (remove-duplicates all-local-keys)))
    (raise-arguments-error 'linker "duplicate local label across artifacts"
                           "labels" all-local-keys))
  (define anchor-keys
    (append*
     (for/list ([a (in-list artifacts)])
       (for/list ([e (in-list (world-artifact-exports a))]
                  #:when (eq? (export-kind e) 'section-anchor))
         (chain-key (link-label->chain (export-symbol e)))))))
  (for ([akey (in-list anchor-keys)])
    (when (member akey all-local-keys)
      (raise-arguments-error 'linker
                             "section-anchor export conflicts with local label"
                             "symbol" akey)))
  ;; Section names are globally unique across artifacts.
  (define all-sections (append* (map world-artifact-sections artifacts)))
  (define sec-names (map section-name all-sections))
  (unless (= (length sec-names) (length (remove-duplicates sec-names)))
    (raise-arguments-error 'linker "duplicate section name across artifacts"
                           "sections" sec-names))
  ;; Build global export table.
  (define export-table (make-hash))
  (define export-list '())
  (for ([a (in-list artifacts)] [idx (in-naturals)])
    (for ([e (in-list (world-artifact-exports a))])
      (define chain (link-label->chain (export-symbol e)))
      (define key (chain-key chain))
      (when (hash-has-key? export-table key)
        (raise-arguments-error 'linker
                               "duplicate exported symbol across artifacts"
                               "symbol" chain))
      (hash-set! export-table key
                 (list 'export-ref (world-artifact-world a) idx e))
      (set! export-list (cons (list chain (world-artifact-world a) e)
                              export-list))))
  ;; Every export symbol must be defined locally (anchor symbols are
  ;; materialized by the linker).
  (for ([a (in-list artifacts)])
    (define local (map chain-key (artifact-local-labels a)))
    (define anchors (map chain-key (artifact-anchor-symbols a)))
    (define section-names
      (map section-name (world-artifact-sections a)))
    (for ([e (in-list (world-artifact-exports a))])
      (define chain (link-label->chain (export-symbol e)))
      (define key (chain-key chain))
      (case (export-kind e)
        [(code data)
         (unless (member key local)
           (raise-arguments-error 'linker
                                  "exported symbol is not defined in artifact sections"
                                  "world" (world-artifact-world a)
                                  "symbol" chain))]
        [(section-anchor)
         (unless (member (export-section e) section-names)
           (raise-arguments-error 'linker
                                  "section-anchor export refers to unknown section"
                                  "world" (world-artifact-world a)
                                  "export" e))])))
  ;; Resolve and validate imports.
  (define all-local-chains
    (append* (map (lambda (a)
                    (append (map chain-key (artifact-local-labels a))
                            (map chain-key (artifact-anchor-symbols a))))
                  artifacts)))
  (define resolved-imports '())
  (for ([a (in-list artifacts)] [idx (in-naturals)])
    (define import-chains
      (map (lambda (i) (chain-key (link-label->chain (import-symbol i))))
           (world-artifact-imports a)))
    (for ([i (in-list (world-artifact-imports a))])
      (define chain (link-label->chain (import-symbol i)))
      (define key (chain-key chain))
      (define target (hash-ref export-table key #f))
      (unless target
        (raise-arguments-error 'linker "unresolved import symbol"
                               "world" (world-artifact-world a)
                               "symbol" chain))
      (define t-world (cadr target))
      (define t-idx (caddr target))
      (define t-export (cadddr target))
      (when (= t-idx idx)
        (raise-arguments-error 'linker "artifact imports its own symbol"
                               "world" (world-artifact-world a)
                               "symbol" chain))
      (unless (entry-kind-shape-equal? i t-export)
        (raise-arguments-error 'linker
                               "import/export kind or ABI mismatch"
                               "import" i
                               "export" t-export))
      (set! resolved-imports
            (cons (list (world-artifact-world a) chain t-world) resolved-imports)))
    ;; Cross-artifact references must be declared imports.
    (define local-set
      (append (map chain-key (artifact-local-labels a))
              (map chain-key (artifact-anchor-symbols a))))
    (define declared-set import-chains)
    (for ([s (in-list (world-artifact-sections a))])
      (for ([it (in-list (section-items s))])
        (for ([ref (in-list (item-ref-chains it))])
          (define rkey (chain-key ref))
          (unless (or (member rkey local-set)
                      (member rkey declared-set))
            (when (or (member rkey all-local-chains)
                      (hash-has-key? export-table rkey))
              (raise-arguments-error 'linker
                                     "cross-artifact reference is not declared as import"
                                     "world" (world-artifact-world a)
                                     "reference" ref)))))))
  (list 'world-link-table
        (list 'exports
              (map (lambda (x) (list (car x) (cadr x) (export-kind (caddr x))))
                   (reverse export-list)))
        (list 'imports (reverse resolved-imports))))

(define (link-world-artifacts artifacts
                              #:base [base default-image-base]
                              #:entry-label [entry-label 'boot]
                              #:extra-sections [extra-sections '()])
  (for ([w (in-list artifacts)])
    (unless (world-artifact? w)
      (raise-arguments-error 'linker "not a world artifact" "artifact" w)))
  (validate-world-links artifacts)
  (define materialized
    (map materialize-artifact-anchors artifacts))
  (define all-sections
    (append (append* (map world-artifact-sections materialized))
            extra-sections))
  ;; Each world artifact keeps its own code/data split.  Combination always
  ;; places the `boot` code section first (so entry/base is stable regardless of
  ;; artifact argument order), then other code sections in artifact order, then
  ;; all data sections in artifact order.
  (define code-sections
    (for/list ([s (in-list all-sections)]
               #:when (eq? (section-kind s) 'code))
      s))
  (define boot-sections
    (filter (lambda (s) (eq? (section-name s) 'boot)) code-sections))
  (define other-code
    (filter (lambda (s) (not (eq? (section-name s) 'boot))) code-sections))
  (define data-sections
    (for/list ([s (in-list all-sections)]
               #:when (not (eq? (section-kind s) 'code)))
      s))
  (link-sections (append boot-sections other-code data-sections)
                 #:base base #:entry-label entry-label))
