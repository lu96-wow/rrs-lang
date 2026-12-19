#lang racket/base

;; Final core IR -> asm s-exp.
;;
;; The emitter resolves slots to frame offsets and expands `call` using the
;; callee's layout.  It does not allocate registers and does not change
;; liveness.  Pseudo instructions (`li`, `la`, `j`) stay in asm for the
;; image/encoder layer.
;;
;; Helpers live in `emit/`: `memory.rkt` (operands and memory access),
;; `ops.rkt` (arithmetic/constants/moves/globals), and `call.rkt`
;; (call/tailcall/return).  This file owns instruction dispatch and module
;; assembly.

(provide emit-fun
         emit-module
         emit-module-globals
         emit-module-metadata
         emit-module-data)

(require racket/list
         "../common/sexp.rkt"
         "ir.rkt"
         "schema.rkt"
         "asm.rkt"
         "asm-upstream.rkt"
         "frame.rkt"
         "registers.rkt"
         "bitset.rkt"
         "types.rkt"
         "emit/memory.rkt"
         "emit/ops.rkt"
         "emit/call.rkt"
         "emit/data.rkt"
         "emit/scheme.rkt"
         "emit/scheme-app.rkt"
         "emit/scheme-data.rkt"
         "emit/boundary.rkt")

;; The materialized asm already contains pregs, so emit only wraps each raw
;; native datum; image passes it upstream unchanged.
(define (emit-asm instr)
  (for/list ([pair (in-list (core-asm-instrs instr))])
    (asm-raw (car pair) (cadr pair))))

;; ---------------------------------------------------------------------------
;; dispatch

(define (emit-instr fun layout globals code-info instr tid point-box boundary-abi)
  (define op (core-instr-op instr))
  (define args (core-instr-args instr))
  (define (target label) (asm-sym (qualify fun label)))
  (cond
    [(eq? op 'tailcall)
     (emit-tailcall fun layout globals code-info instr tid)]
    [(eq? op 'tailcall-ptr)
     (emit-tailcall-ptr fun layout instr tid)]
    [(eq? op 'tailcall-app)
     (values (emit-tailcall-app fun layout globals code-info boundary-abi
                                (unbox point-box) instr)
             tid)]
    [(eq? op 'tailcall-app-list)
     (values (emit-tailcall-app-list fun layout instr) tid)]
    [(eq? op 'snapshot-capture)
     (values (emit-snapshot-capture fun layout instr tid) (add1 tid))]
    [(eq? op 'resume-continuation)
     (values (emit-resume-continuation fun layout instr tid) (add1 tid))]
    [else
     (define insns
       (case op
         [(const)
          (emit-const fun layout (instr-arg instr 0) (instr-arg instr 1))]
         [(mov)
          (emit-mov fun layout (instr-arg instr 0) (instr-arg instr 1))]
         [(binop)
          (emit-binop (instr-arg instr 0) (instr-arg instr 1)
                      (instr-arg instr 2) (instr-arg instr 3))]
         [(cmp)
          (emit-cmp (instr-arg instr 0) (instr-arg instr 1)
                    (instr-arg instr 2) (instr-arg instr 3))]
         [(norm)
          (emit-norm (instr-arg instr 0) (instr-arg instr 1) (instr-arg instr 2))]
         [(lea)
          (emit-lea layout (instr-arg instr 0) (instr-arg instr 1)
                    (instr-arg instr 2))]
         [(load)
          (emit-load* layout (instr-arg instr 0) (instr-arg instr 1)
                      (instr-arg instr 2) (instr-arg instr 3))]
         [(store)
          (emit-store* layout (instr-arg instr 0) (instr-arg instr 1)
                       (instr-arg instr 2) (instr-arg instr 3))]
         [(copy-bytes)
          (emit-copy-bytes layout (instr-arg instr 0) (instr-arg instr 1)
                           (core-operand-imm-value (instr-arg instr 2)))]
         [(zero-bytes)
          (emit-zero-bytes layout (instr-arg instr 0)
                           (core-operand-imm-value (instr-arg instr 1)))]
         [(global-get)
          (emit-global-get layout globals (instr-arg instr 0)
                           (instr-arg instr 1))]
         [(global-set)
          (emit-global-set layout globals (instr-arg instr 0)
                           (instr-arg instr 1))]
         [(call) (emit-call fun layout globals code-info instr)]
         [(boundary-call) (emit-boundary-call fun layout globals code-info instr boundary-abi)]
         [(app) (emit-app fun layout globals code-info boundary-abi (unbox point-box) instr)]
         [(app-list) (emit-app-list fun layout instr)]
         [(alloc)
          (define point (unbox point-box))
          (unless point
            (errorf 'emit "scheme alloc in ~a has no preceding safepoint"
                    (core-fun-label fun)))
          (emit-alloc fun layout globals code-info boundary-abi instr point)]
         [(state-get)
          (emit-state-get (instr-arg instr 0) (instr-arg instr 1) layout)]
         [(snapshot-capture)
          (error 'emit "unreachable snapshot-capture dispatch")]
         [(resume-point)
          (emit-resume-point fun layout instr)]
         [(resume-continuation)
          (error 'emit "unreachable resume-continuation dispatch")]
         [(abort-to-prompt)
          (emit-abort-to-prompt fun layout instr)]
         [(trap) (emit-trap)]
         [(call-ptr) (emit-call-ptr fun layout instr)]
         [(safepoint)
          (set-box! point-box (instr-arg instr 0))
          (list (asm-label (qualify fun (instr-arg instr 0))))]
         [(jump) (list (asm-insn 'j (target (instr-arg instr 0))))]
         [(brz)
          (define-values (pre r) (value->reg (instr-arg instr 0) 'x31))
          (append pre
                  (list (asm-insn 'beq r 'x0 (target (instr-arg instr 1)))
                        (asm-insn 'j (target (instr-arg instr 2)))))]
         [(brnz)
          (define-values (pre r) (value->reg (instr-arg instr 0) 'x31))
          (append pre
                  (list (asm-insn 'bne r 'x0 (target (instr-arg instr 1)))
                        (asm-insn 'j (target (instr-arg instr 2)))))]
         [(ret) (emit-ret fun layout (instr-arg instr 0))]
         [(asm) (emit-asm instr)]
         [else (errorf 'emit "unknown op ~a" op)]))
     (values insns tid)]))

(define (emit-fun fun layout globals code-info boundary-abi)
  (define blocks (core-fun-blocks fun))
  (define point-box (box #f))
  (define fn-label-chunk (list (asm-label (core-fun-label fun))))
  (define-values (chunks-rev _tid)
    (for/fold ([chunks (list fn-label-chunk)] [tid 0]) ([b (in-list blocks)])
      (define block-label
        (list (asm-label (qualify fun (core-block-label b)))))
      (define-values (block-chunks-rev tid*)
        (for/fold ([cs (cons block-label chunks)] [t tid])
                  ([instr (in-list (core-block-instrs b))])
          (define-values (out t*)
            (emit-instr fun layout globals code-info instr t point-box boundary-abi))
          (values (cons out cs) t*)))
      (define term (core-block-term b))
      (if term
          (let-values ([(out t*)
                        (emit-instr fun layout globals code-info term tid*
                                    point-box boundary-abi)])
            (values (cons out block-chunks-rev) t*))
          (values block-chunks-rev tid*))))
  (append* (reverse chunks-rev)))

(define (emit-module module frame-map [boundary-abi '()])
  (define globals
    (for/hash ([g (in-list (core-module-globals module))])
      (values (core-global-label g) (core-global-type g))))
  (define funs (core-module-funs module))
  (define code-info
    (for/hash ([f (in-list funs)])
      (define label (core-fun-label f))
      (define layout (frame-map-layout frame-map label))
      (unless layout
        (errorf 'emit "no frame layout for ~a" label))
      (values label (cons f layout))))
  (define scheme-module?
    (for/or ([f (in-list funs)]) (core-fun-scheme? f)))
  (define base-helpers
    (append
     (list
      (asm-label 'underflow_entry)
      (asm-insn 'ld 'x30 abi-seg 40)
      (asm-insn 'ld 'x31 abi-seg 48)
      (asm-insn 'ld 'x29 abi-seg 0)
      (asm-insn 'beq 'x29 abi-zero (asm-sym 'stack-fault))
      (asm-insn 'addi abi-seg 'x29 0)
      (asm-insn 'ld 'x29 abi-seg 16)
      (asm-insn 'add abi-slim abi-seg 'x29)
      (asm-insn 'add abi-sfp abi-seg 'x31)
      (asm-insn 'jalr 'x0 'x30 0)
      (asm-label 'stack-fault))
     (list (asm-insn 'li 'x31 #x10000000))
     (append*
      (for/list ([ch (in-list (string->list "STACK OVERFLOW\n"))])
        (list (asm-insn 'li 'x30 (char->integer ch))
              (asm-insn 'sb 'x30 'x31 0))))
     (list
      (asm-insn 'li 'x17 93)
      (asm-insn 'li 'x10 0)
      (asm-insn 'ecall)
      (asm-label 'stack-fault-spin)
      (asm-insn 'j (asm-sym 'stack-fault-spin)))))
  (define runtime-helpers
    (if scheme-module?
        (append base-helpers (scheme-runtime-helpers))
        base-helpers))
  (make-asm
   (append
    (append*
     (for/list ([f (in-list funs)])
       (define label (core-fun-label f))
       (emit-fun f (cdr (hash-ref code-info label)) globals code-info boundary-abi)))
    runtime-helpers)))

;; ---------------------------------------------------------------------------
;; module global data items

;; rt call descriptors are emitted only for rt functions (no scheme meta).
(define (rt-call-desc-items f frame-map)
  (define label (core-fun-label f))
  (define layout (frame-map-layout frame-map label))
  (unless layout
    (errorf 'emit "no frame layout for descriptor ~a" label))
  (define param-offsets (map cadr (frame-layout-params layout)))
  (define desc-label (call-desc-label label))
  (append
   (list (list 'align 8)
         (asm-label desc-label)
         (list 'value 8
               (list '- (asm-label-chain label)
                     (asm-label-chain desc-label)))
         (list 'value 8 (frame-layout-size layout)))
   (for/list ([off (in-list param-offsets)])
     (list 'value 8 off))))

(define (emit-module-globals module)
  (append*
   (for/list ([g (in-list (core-module-globals module))])
     (define t (core-global-type g))
     (define init (core-global-init g))
     (define agg? (type-aggregate? t))
     (define size (if agg? (type-size t) (type-width t)))
     (define align (if agg? (type-align t) (max 1 (min 8 size))))
     (define payload
       (cond
         [agg? (list 'reserve size)]
         [(and (pair? init) (eq? (car init) 'bytes))
          (list 'bytes (apply bytes (cadr init)))]
         [(and (core-operand-imm? init)
               (exact-integer? (core-operand-imm-value init)))
          (list 'value size (u64 (core-operand-imm-value init)))]
         [(and (core-operand-global? init) (= size 8))
          (list 'value 8
                (asm-label-chain (core-operand-global-label init)))]
         [else (list 'reserve size)]))
     (list (list 'align align)
           (asm-label (core-global-label g))
           payload))))

(define (emit-module-metadata module [frame-map #f])
  (if (not frame-map)
      '()
      (let ([scheme? (for/or ([f (in-list (core-module-funs module))])
                       (core-fun-scheme? f))])
        (if scheme?
            (append
             (append*
              (for/list ([f (in-list (core-module-funs module))]
                         #:unless (core-fun-scheme? f))
                (rt-call-desc-items f frame-map)))
             (scheme-module-metadata-items module frame-map))
            (append*
             (for/list ([f (in-list (core-module-funs module))])
               (rt-call-desc-items f frame-map)))))))

(define (emit-module-data module [frame-map #f])
  (append (emit-module-globals module)
          (emit-module-metadata module frame-map)))
