#lang racket/base

;; Compiler-generated rt-only `__init` and frozen raw `init-desc`.
;;
;; Boot loads the fixed rt roles from init-desc and jumps to `__init`.
;; `__init` initializes the rt stack header/fake frame, mirrors rt fixed roles
;; into world-context, then jumps to the world entry from init-desc.

(provide rt-world-init-code-items
         world-init-desc-items)

(require racket/list
         "asm.rkt"
         "registers.rkt"
         "rt-abi.rkt"
         "emit/data.rkt")

(define (i mnemonic . operands) (apply asm-insn mnemonic operands))

(define (rt-init-insns halt-label)
  (append
   (list
    (i 'sd 'x0 abi-seg 0)
    (i 'sd 'x0 abi-seg 8)
    (i 'sub 'x30 abi-slim abi-seg)
    (i 'sd 'x30 abi-seg 16)
    (i 'sd 'x0 abi-seg 24)
    (i 'li 'x30 1)
    (i 'sd 'x30 abi-seg 32)
    (i 'sd 'x0 abi-seg 40)
    (i 'sd 'x0 abi-seg 48)
    (i 'sd 'x0 abi-seg 56)
    (i 'addi abi-sfp abi-seg 64)
    (i 'la 'x30 (asm-sym halt-label))
    (i 'sd 'x30 abi-sfp 0)
    (i 'sd 'x0 abi-sfp 8)
    (i 'sd 'x0 abi-sfp 16)
    (i 'sd abi-seg abi-ctx (rt-context-offset 'rt-seg))
    (i 'sd abi-slim abi-ctx (rt-context-offset 'rt-slim))
    (i 'sd abi-sfp abi-ctx (rt-context-offset 'rt-sfp))
    (i 'sd abi-seg-lim abi-ctx (rt-context-offset 'rt-arena-lim))
    (i 'sd abi-seg-ap abi-ctx (rt-context-offset 'rt-arena-ap)))))

(define (dispatch-insns)
  (list
   (i 'la 'x31 (asm-sym 'init-desc))
   (i 'ld 'x29 'x31 (rt-init-desc-offset 'entry))
   (i 'add 'x29 'x31 'x29)
   (i 'jalr 'x0 'x29 0)))

(define (rt-world-init-code-items #:halt-label [halt-label 'halt])
  (append
   (list (asm-label '__init))
   (rt-init-insns halt-label)
   (dispatch-insns)))

(define (word n) (list 'value 8 n))

(define (world-init-desc-items #:entry-world [entry-world 'rt]
                               #:entry-label [entry-label 'main]
                               #:halt-label [halt-label 'halt])
  (unless (eq? entry-world 'rt)
    (raise-arguments-error 'world-init-desc
                           "rt layer only emits rt entry-world descriptors"
                           "entry-world" entry-world))
  (define (abs-word label) (data-rel-ref label 'init-desc))
  (define (opt-word used? label) (if used? (abs-word label) (word 0)))
  ;; 176B frozen layout: every field slot emitted in order.
  (list
   (asm-label 'init-desc)
   (word 1)                         ; entry-world: 1 = rt
   (abs-word entry-label)
   (abs-word rt-context-label)
   (word 0)                         ; external-runtime-state
   (word 0)                         ; external-code-map
   (word 0)                         ; external-underflow-entry
   (word 0)                         ; external-global-roots
   (word 0)                         ; external-stack-arena
   (word 0)                         ; external-stack-arena-end
   (word 0)                         ; external-heap-a
   (word 0)                         ; external-heap-a-end
   (word 0)                         ; external-heap-b
   (word 0)                         ; external-heap-b-end
   (abs-word halt-label)
   (abs-word rt-stack-label)
   (abs-word rt-stack-end-label)
   (abs-word rt-arena-label)
   (abs-word rt-arena-end-label)
   (word 0)                         ; legacy external seg-ap
   (word 0)                         ; legacy external seg-lim
   (word 0)                         ; external-snapshot-arena
   (word 0)))                       ; external-snapshot-arena-end
