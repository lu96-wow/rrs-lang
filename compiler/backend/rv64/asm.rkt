#lang racket/base

;; Backend assembly-item container consumed by the image assembler.

(provide (struct-out asm-program)
         append-section-start)

(require racket/list
         "../../../refs/racket-s-compiler/riscv/riscv-compiler/api.rkt")

(struct asm-program
  (program-items
   rich-data defined-labels
   rodata-labels
   data-rich-data data-labels
   bss-items bss-labels
   source-map)
  #:transparent)

;; Assemble a data section with exactly one canonical start label.  Pre-emit
;; skeletons and post-L5 descriptor assembly can both provide the start label;
;; this helper strips any existing copies and prepends one only when the final
;; section is non-empty.  ITEMS are rich-data items; LABELS are the section's
;; label entries (each a path list, e.g. (rt_rodata_start)).
(define (label-item-path it)
  (and (pair? it)
       (eq? (car it) 'label)
       (pair? (cdr it))
       (normalize-path (cdr it))))

(define (append-section-start label
                              base-items base-labels
                              extra-items extra-labels)
  (define start-path (normalize-path (list label)))
  (define kept-items
    (for/list ([it (in-list (append base-items extra-items))]
               #:unless (equal? (label-item-path it) start-path))
      it))
  (define kept-labels
    (for/list ([l (in-list (append base-labels extra-labels))]
               #:unless (equal? (normalize-path l) start-path))
      l))
  (cond
    [(null? kept-items) (values '() '())]
    [else
     (values (append (list (list 'label label)) kept-items)
             (append (list (list label)) kept-labels))]))
