#lang racket/base

;; Final core IR -> asm s-exp (profile-driven).
;;
;; Neutral core ops are implemented here.  Profile ops supply an emit handler
;; in their op-spec; handler receives an explicit emit-context and emit-state.
;; Module helpers and metadata come from the profile's ABI/metadata hooks.

(provide emit-fun/profile
         emit-module/profile
         emit-module-globals
         emit-module-metadata/profile
         emit-module-data/profile)

(require racket/list
         "../common/sexp.rkt"
         "ir.rkt"
         "schema.rkt"
         "profile.rkt"
         "asm.rkt"
         "asm-upstream.rkt"
         "frame.rkt"
         "registers.rkt"
         "types.rkt"
         "emit/context.rkt"
         "emit/memory.rkt"
         "emit/ops.rkt"
         "emit/data.rkt")

(define (emit-asm instr)
  (for/list ([pair (in-list (core-asm-instrs instr))])
    (asm-raw (car pair) (cadr pair))))

(define (emit-builtin-op ctx instr state)
  (define op (core-instr-op instr))
  (define fun (emit-context-fun ctx))
  (define layout (emit-context-layout ctx))
  (define globals (emit-context-globals ctx))
  (define (target label) (asm-sym (qualify fun label)))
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
      [(asm) (emit-asm instr)]
      [else #f]))
  (values insns state))

(define (emit-instr/profile ctx instr state)
  (define op (core-instr-op instr))
  (define spec (profile-op (emit-context-profile ctx) op))
  (cond
    [(and spec (op-spec-emit spec))
     ((op-spec-emit spec) ctx instr state)]
    [else
     (define-values (insns state*)
       (emit-builtin-op ctx instr state))
     (unless insns
       (errorf 'emit "unknown op or missing profile emit handler: ~a" op))
     (values insns state*)]))

(define (emit-fun/profile profile fun layout globals code-info
                          #:options [options '()]
                          #:metadata [metadata '()])
  (define ctx (emit-context profile fun layout globals code-info options metadata))
  (define fn-label-chunk (list (asm-label (core-fun-label fun))))
  (define-values (chunks-rev _state)
    (for/fold ([chunks (list fn-label-chunk)] [st (make-emit-state)])
              ([b (in-list (core-fun-blocks fun))])
      (define block-label (list (asm-label (qualify fun (core-block-label b)))))
      (define-values (block-chunks-rev st*)
        (for/fold ([cs (cons block-label chunks)] [s st])
                  ([instr (in-list (core-block-instrs b))])
          (define-values (out s*) (emit-instr/profile ctx instr s))
          (values (cons out cs) s*)))
      (define term (core-block-term b))
      (if term
          (let-values ([(out s*) (emit-instr/profile ctx term st*)])
            (values (cons out block-chunks-rev) s*))
          (values block-chunks-rev st*))))
  (append* (reverse chunks-rev)))

(define (emit-module/profile profile module frame-map
                             #:options [options '()]
                             #:metadata [metadata '()])
  (define globals
    (for/hash ([g (in-list (core-module-globals module))])
      (values (core-global-label g) (core-global-type g))))
  (define funs (core-module-funs module))
  (define code-info
    (for/hash ([f (in-list funs)])
      (define label (core-fun-label f))
      (define layout (frame-map-layout frame-map label))
      (unless layout (errorf 'emit "no frame layout for ~a" label))
      (values label (cons f layout))))
  (define abi (backend-profile-abi profile))
  (define helpers ((abi-profile-helpers abi) profile))
  (make-asm
   (append
    (append*
     (for/list ([f (in-list funs)])
       (define label (core-fun-label f))
       (emit-fun/profile profile f (cdr (hash-ref code-info label))
                         globals code-info
                         #:options options
                         #:metadata metadata)))
    helpers)))

;; ---------------------------------------------------------------------------
;; module globals and metadata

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

(define (emit-module-metadata/profile profile module frame-map
                                      #:options [options '()])
  (define meta (backend-profile-metadata profile))
  ((metadata-profile-module-metadata-emitter meta)
   profile module frame-map options))

(define (emit-module-data/profile profile module frame-map
                                  #:options [options '()])
  (append (emit-module-globals module)
          (emit-module-metadata/profile profile module frame-map
                                        #:options options)))
