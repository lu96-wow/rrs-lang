#lang racket/base

;; Backend assembly-item container (consumed by the image assembler).

(provide (struct-out asm-program))

(struct asm-program (program-items rich-data defined-labels rodata-labels)
  #:transparent)
