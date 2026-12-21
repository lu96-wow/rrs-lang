#lang racket/base

;; Shared language-neutral core IR records.

(provide (struct-out core-module-index)
         (struct-out core-function)
         (struct-out core-param)
         (struct-out core-global)
         (struct-out core-vreg)
         (struct-out core-slot)
         (struct-out core-block)
         (struct-out core-instr)
         (struct-out core-term)
         (struct-out vreg-operand)
         (struct-out slot-operand)
         (struct-out global-operand)
         (struct-out code-operand)
         (struct-out imm-operand)
         (struct-out preg-operand)
         (struct-out inline-asm)
         (struct-out asm-bind)
         (struct-out final-inline-asm)
         (struct-out init-imm)
         (struct-out init-global-ref)
         (struct-out init-code-ref)
         (struct-out init-bytes)
         make-core-module-index make-core-function make-core-param
         make-core-global make-core-vreg make-core-slot make-core-block
         make-core-instr make-core-term
         make-vreg-operand make-slot-operand make-global-operand
         make-code-operand make-imm-operand make-preg-operand
         make-inline-asm make-asm-bind make-final-inline-asm
         make-init-imm make-init-global-ref make-init-code-ref make-init-bytes
         core-fun-instrs core-fun-vreg-by-id core-fun-slot-by-id
         core-fun-with-vregs core-fun-with-slots core-fun-with-blocks
         core-term-op? core-term-ops
         operand? operand->datum
         core-function-nvregs core-function-nslots)

(require racket/list
         "info/api.rkt"
         "types.rkt")

(struct core-module-index
  (module-id global-ids function-ids entry-label image-init-label)
  #:transparent)

(struct core-function
  (id label name params ret-type vregs slots entry-block blocks srcloc meta)
  #:transparent)

(struct core-param (slot-id) #:transparent)
(struct core-global (id label type init srcloc) #:transparent)

(struct core-vreg (id type kind name key) #:transparent)
(struct core-slot (id type kind name key) #:transparent)
(struct core-block (label instrs term srcloc) #:transparent)
(struct core-instr (op origin operands) #:transparent)
(struct core-term (op origin operands) #:transparent)

(struct vreg-operand (id) #:transparent)
(struct slot-operand (id) #:transparent)
(struct global-operand (label) #:transparent)
(struct code-operand (label) #:transparent)
(struct imm-operand (value) #:transparent)
(struct preg-operand (preg) #:transparent)

(struct asm-bind (name id mode) #:transparent)
(struct inline-asm (bindings fixed effects reads writes instrs) #:transparent)
(struct final-inline-asm (effects instrs) #:transparent)

(struct init-imm (value) #:transparent)
(struct init-global-ref (label) #:transparent)
(struct init-code-ref (label) #:transparent)
(struct init-bytes (bytes) #:transparent)

(define (make-core-module-index mid globals funs entry init)
  (core-module-index mid globals funs entry init))
(define (make-core-function id label name params ret vregs slots entry blocks
                            srcloc [meta #f])
  (core-function id label name params ret vregs slots entry blocks srcloc meta))
(define (make-core-param slot-id) (core-param slot-id))
(define (make-core-global id label type init srcloc)
  (core-global id label type init srcloc))
(define (make-core-vreg id type kind name key) (core-vreg id type kind name key))
(define (make-core-slot id type kind name key) (core-slot id type kind name key))
(define (make-core-block label instrs term srcloc)
  (core-block label instrs term srcloc))
(define (make-core-instr op origin operands) (core-instr op origin operands))
(define (make-core-term op origin operands) (core-term op origin operands))
(define (make-vreg-operand id) (vreg-operand id))
(define (make-slot-operand id) (slot-operand id))
(define (make-global-operand label) (global-operand label))
(define (make-code-operand label) (code-operand label))
(define (make-imm-operand v) (imm-operand v))
(define (make-preg-operand p) (preg-operand p))
(define (make-asm-bind name id mode) (asm-bind name id mode))
(define (make-inline-asm bindings fixed effects reads writes instrs)
  (inline-asm bindings fixed effects reads writes instrs))
(define (make-final-inline-asm effects instrs) (final-inline-asm effects instrs))
(define (make-init-imm v) (init-imm v))
(define (make-init-global-ref l) (init-global-ref l))
(define (make-init-code-ref l) (init-code-ref l))
(define (make-init-bytes b) (init-bytes b))

(define (operand? x)
  (or (vreg-operand? x) (slot-operand? x) (global-operand? x)
      (code-operand? x) (imm-operand? x) (preg-operand? x)))

(define (operand->datum o)
  (cond
    [(vreg-operand? o) (list 'v (vreg-operand-id o))]
    [(slot-operand? o) (list 's (slot-operand-id o))]
    [(global-operand? o) (list 'g (label->datum (global-operand-label o)))]
    [(code-operand? o) (list 'c (label->datum (code-operand-label o)))]
    [(imm-operand? o) (list 'i (imm-operand-value o))]
    [(preg-operand? o) (list 'p (preg-operand-preg o))]
    [else o]))

(define term-ops
  '(jump brz brnz ret tailcall tailcall-ptr tailcall-app tailcall-app-list trap))
(define (core-term-op? op) (and (memq op term-ops) #t))
(define core-term-ops term-ops)

(define (core-fun-instrs f)
  (append*
   (for/list ([b (in-list (core-function-blocks f))])
     (append (core-block-instrs b)
             (if (core-block-term b) (list (core-block-term b)) '())))))

(define (core-function-nvregs f) (length (core-function-vregs f)))
(define (core-function-nslots f) (length (core-function-slots f)))

(define (core-fun-vreg-by-id f id)
  (findf (lambda (v) (= id (core-vreg-id v))) (core-function-vregs f)))
(define (core-fun-slot-by-id f id)
  (findf (lambda (s) (= id (core-slot-id s))) (core-function-slots f)))

(define (core-fun-with-vregs f vregs)
  (struct-copy core-function f [vregs vregs]))
(define (core-fun-with-slots f slots)
  (struct-copy core-function f [slots slots]))
(define (core-fun-with-blocks f blocks)
  (struct-copy core-function f [blocks blocks]))
