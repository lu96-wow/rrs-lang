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
         section-table)

(require racket/list
         "../common/sexp.rkt"
         "asm.rkt"
         "asm-upstream.rkt"
         "relax.rkt"
         "world.rkt"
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
                       #:entry-label [entry-label 'scheme-boot])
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

(define (link-world-artifacts artifacts
                              #:base [base default-image-base]
                              #:entry-label [entry-label 'scheme-boot]
                              #:extra-sections [extra-sections '()])
  (for ([w (in-list artifacts)])
    (unless (world-artifact? w)
      (raise-arguments-error 'linker "not a world artifact" "artifact" w)))
  (define all-sections
    (append (append* (map world-artifact-sections artifacts))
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
