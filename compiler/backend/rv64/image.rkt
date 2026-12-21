#lang racket/base

;; RV64 flat image assembly from an asm-program.
;;
;; The external riscv-compiler assembles materialized segments; this module
;; owns the platform segment map (text/rodata/data/bss) and flattens the
;; materialized segments into the flat QEMU-virt image.

(provide rv64-image-bytes)

(require racket/list
         "../../abi/api.rkt"
         "asm.rkt"
         "target.rkt"
         "../../../refs/racket-s-compiler/riscv/riscv-compiler/api.rkt")

;; ---------------------------------------------------------------------------
;; image assembly

(define rv64-target target-rv64-base)

(define (label-ref name) (list name))

(define (build-segments build)
  (filter (lambda (x) (and (pair? x) (eq? (car x) 'segment))) (cdr build)))

(define (segment-field seg key)
  (define p (assoc key (cdr seg)))
  (and p (cadr p)))

(define (segment-named build name)
  (for/first ([seg (in-list (build-segments build))]
              #:when (equal? (segment-field seg 'name) name))
    seg))

(define (rv64-image-bytes asm)
  (define program-items (asm-program-program-items asm))
  (define rich-data (asm-program-rich-data asm))
  (define code-labels (asm-program-defined-labels asm))
  (define rodata-labels (asm-program-rodata-labels asm))
  (define code-start rv64-image-code-start)
  (define code-end rv64-image-code-end)
  (define rodata-start rv64-image-rodata-start)
  (define rodata-end rv64-image-rodata-end)
  ;; TODO(B-04): data/bss/global slots and module-init segments are not yet
  ;; emitted; only code and rodata are materialized.
  (define layout-spec
    `((origin ,code-start)
      (segments
       (segment (name c) (kind code)
                (start ,code-start) (end ,code-end) (align 16))
       (segment (name rodata) (kind data)
                (start ,rodata-start) (end ,rodata-end) (align 8)))
      (place c ,@(map label-ref code-labels))
      (place rodata ,@(map (lambda (chain) chain) rodata-labels))))
  (define seeds
    (list (cons 'program-items program-items)
          (cons 'rich-data rich-data)
          (cons 'layout-spec layout-spec)))
  (define ctx (run-flow rv64-target default-flow seeds))
  (define build (flow-value ctx 'build))

  ;; Flatten materialized segments (c / rodata) into one little flat image
  ;; starting at code-start.  Gaps are zero-filled; hole/bss segments are not
  ;; materialized in the file.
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
      (max end (+ start len))))
  (define out (make-bytes (- top code-start) 0))
  (for ([m (in-list materialized)])
    (define start (cadr m))
    (define bs (caddr m))
    (when (> (bytes-length bs) 0)
      (bytes-copy! out (- start code-start) bs)))
  out)
