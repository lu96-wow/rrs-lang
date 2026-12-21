#lang racket/base

;; RV64 flat image assembly from an asm-program.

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

(define (rv64-image-bytes asm)
  (define program-items (asm-program-program-items asm))
  (define rich-data (asm-program-rich-data asm))
  (define labels (asm-program-defined-labels asm))
  (define code-start rv64-image-code-start)
  (define code-end rv64-image-code-end)
  (define layout-spec
    `((origin ,code-start)
      (segments
       (segment (name c) (kind code)
                (start ,code-start) (end ,code-end) (align 16)))
      (place c ,@(map label-ref labels))))
  (define seeds
    (list (cons 'program-items program-items)
          (cons 'rich-data rich-data)
          (cons 'layout-spec layout-spec)))
  (define ctx (run-flow rv64-target default-flow seeds))
  (define build (flow-value ctx 'build))
  (define seg
    (for/first ([x (in-list (cdr build))]
                #:when (and (pair? x)
                            (eq? (car x) 'segment)
                            (equal? (cadr (assoc 'name (cdr x))) 'c)))
      x))
  (unless seg (error 'rv64-codegen "missing code segment in build"))
  (define raw-bytes (cadr (assoc 'bytes (cdr seg))))
  (if (bytes? raw-bytes)
      raw-bytes
      (apply bytes raw-bytes)))
