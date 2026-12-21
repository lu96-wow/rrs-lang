#lang racket/base

;; RV64 flat image assembly from an asm-program.
;;
;; Segment map: code (c), rodata, data, hole bss.  The external riscv-compiler
;; performs data expansion, flattening, layout, binding and encoding; this
;; module owns the platform addresses and flattens materialized segments into
;; one little-endian flat image starting at code-start.  Hole segments (bss)
;; keep addresses in the link table but contribute no file bytes.

(provide rv64-image-bytes)

(require racket/list
         "../../abi/api.rkt"
         "asm.rkt"
         "target.rkt"
         "../../../refs/racket-s-compiler/riscv/riscv-compiler/api.rkt")

;; ---------------------------------------------------------------------------
;; image assembly

(define rv64-target target-rv64-base)

(define flow-stages
  '(flatten lower-code validate emit-unit layout check bind-labels encode))

(define (label-ref name) (list name))

(define (build-segments build)
  (filter (lambda (x) (and (pair? x) (eq? (car x) 'segment))) (cdr build)))

(define (segment-field seg key)
  (define p (assoc key (cdr seg)))
  (and p (cadr p)))

(define (place-clause seg labels)
  (if (null? labels)
      '()
      (list (cons 'place (cons seg labels)))))

(define (rv64-image-bytes asm)
  (define program-items (asm-program-program-items asm))
  (define rodata-items (expand-data (asm-program-rich-data asm)))
  (define data-items* (expand-data (asm-program-data-rich-data asm)))
  (define bss-items (asm-program-bss-items asm))
  (define all-data-items (append rodata-items data-items* bss-items))
  (define code-labels (asm-program-defined-labels asm))
  (define rodata-labels (asm-program-rodata-labels asm))
  (define data-labels (asm-program-data-labels asm))
  (define bss-labels (asm-program-bss-labels asm))
  (define code-start rv64-image-code-start)
  (define code-end rv64-image-code-end)
  (define rodata-start rv64-image-rodata-start)
  (define rodata-end rv64-image-rodata-end)
  (define data-start rv64-image-data-start)
  (define data-end rv64-image-data-end)
  (define bss-start rv64-image-bss-start)
  (define bss-end rv64-image-bss-end)
  (define layout-spec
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
      (place c ,@(map label-ref code-labels))
      (place rodata ,@rodata-labels)
      ,@(place-clause 'data data-labels)
      ,@(place-clause 'bss bss-labels)))
  (define seeds
    (list (cons 'program-items program-items)
          (cons 'data-items all-data-items)
          (cons 'layout-spec layout-spec)))
  (define ctx (run-flow rv64-target flow-stages seeds))
  (define build (flow-value ctx 'build))

  ;; Flatten materialized segments (c / rodata / data) into one little flat
  ;; image starting at code-start.  Gaps are zero-filled; hole/bss segments
  ;; are omitted from file bytes and rely on zero-initialized RAM.
  (define materialized
    (for/list ([seg (in-list (build-segments build))]
               #:when (member (segment-field seg 'name) '(c rodata data)))
      (define bytes (segment-field seg 'bytes))
      (define start (segment-field seg 'start))
      (define b (cond
                  [(bytes? bytes) bytes]
                  [(list? bytes) (apply bytes bytes)]
                  [else (error 'rv64-image-bytes "bad segment bytes: ~s" bytes)]))
      (list (segment-field seg 'name) start b)))
  (define top
    (for/fold ([end code-start]) ([m (in-list materialized)])
      (define start (cadr m))
      (define len (bytes-length (caddr m)))
      (if (positive? len)
          (max end (+ start len))
          end)))
  (define out (make-bytes (- top code-start) 0))
  (for ([m (in-list materialized)])
    (define start (cadr m))
    (define bs (caddr m))
    (when (> (bytes-length bs) 0)
      (bytes-copy! out (- start code-start) bs)))
  out)
