#lang racket/base

;; RV64 backend for the scheme minimal core (fixnum/immediate value slots,
;; closures, module globals, bump allocation).  Reuses the shared MIR, liveness,
;; frame/metadata descriptors and segmented-stack helper protocol.

(provide compile-scheme-program
         compile-scheme-program/asm)

(require racket/list
         racket/match
         racket/vector
         "../../abi/api.rkt"
         "../../lang/scheme/ast.rkt"
         "asm.rkt"
         "target.rkt"
         "layout.rkt"
         "frame.rkt"
         "metadata.rkt"
         "runtime-abi.rkt"
         "mir.rkt"
         "liveness.rkt"
         "jump.rkt"
         "image.rkt"
         "scheme-lower.rkt")

(define (label-ref name) (list name))
(define (sc-global-chain id) (list 'sc_global id))
(define (segment-cursor-chain) (list 'rt_runtime 'segment_cursor))

(define (compile-scheme-program/asm program)
  (define mir (lower-sc-program program))
  (define functions (mir-program-functions mir))
  (define entry-name (mir-program-entry mir))
  (define analyses
    (for/hash ([f (in-vector functions)])
      (values (mir-function-name f) (analyze-mir-function f))))
  (define frame-sizes
    (for/hash ([f (in-vector functions)])
      (define name (mir-function-name f))
      (values name (mir-analysis-frame-size (hash-ref analyses name)))))
  (define max-segment-frame
    (- rv64-segment-size abi-segment-first-frame-offset))
  (for ([(fname fsize) (in-hash frame-sizes)])
    (when (> fsize max-segment-frame)
      (error 'rv64-scheme-codegen
             "function ~a frame size ~a exceeds segment capacity ~a"
             fname fsize max-segment-frame)))

  (define boot-label (runtime-label 'boot))
  (define halt-label (runtime-label 'halt))
  (define overflow-helper-label (runtime-label 'stack-overflow))
  (define underflow-label (runtime-label 'stack-underflow))

  (define (emit-fn f)
    (define name (mir-function-name f))
    (define analysis (hash-ref analyses name))
    (define body (mir-function-body f))
    (define nparams (mir-function-nparams f))
    (define frame-size (hash-ref frame-sizes name))
    (define alloc (mir-analysis-allocation analysis))
    (define slot-classes (mir-analysis-slot-classes analysis))
    (define exit-label (string->symbol (format "rt_exit_~a" name)))
    (define out-rev '())
    (define (emit! . xs) (set! out-rev (cons xs out-rev)))
    (define code-map-rev '())
    (define deferred-stubs-rev '())
    (define label-counter 0)
    (define (fresh-label tag)
      (define l (string->symbol (format "rt_~a_~a_~a" name tag label-counter)))
      (set! label-counter (add1 label-counter))
      l)
    (define (defer-stub! thunk)
      (set! deferred-stubs-rev (cons thunk deferred-stubs-rev)))
    (define (slot-off v) (frame-slot-offset (vector-ref alloc v)))
    (define (emit-store dst)
      (emit! (list 'sd (slot-off dst) R-sfp R-t0)))
    (define (emit-size-check-fail!)
      (emit! (list 'li R-rv 255))
      (emit! (jump-form halt-label)))

    (define (emit-overflow-header! newseg-reg ret-l)
      ;; newseg-reg holds new segment base; old R-sfp/R-seg still caller.
      (emit! (list 'sd abi-segment-link-offset newseg-reg R-seg))
      (emit! (list 'sd abi-segment-owner-offset newseg-reg R-zero))
      (emit! (list 'li R-t0 rv64-segment-size))
      (emit! (list 'sd abi-segment-limit-offset newseg-reg R-t0))
      (emit! (list 'sd abi-segment-used-offset newseg-reg R-zero))
      (emit! (list 'sd abi-segment-flags-offset newseg-reg R-zero))
      (emit! (list 'la-pcrel R-t0 (label-ref ret-l)))
      (emit! (list 'sd abi-segment-ur-ret-addr-offset newseg-reg R-t0))
      (emit! (list 'sub R-t0 R-sfp R-seg))
      (emit! (list 'sd abi-segment-ur-parent-sfp-offset newseg-reg R-t0))
      (emit! (list 'sd abi-segment-reserved-offset newseg-reg R-zero)))

    (define (emit-bool-from-01!)
      ;; t0 holds 0/1 -> scheme immediate false/true: (b << 3) + 3
      (emit! (list 'li R-t2 abi-tag-bits))
      (emit! (list 'sll R-t0 R-t0 R-t2))
      (emit! (list 'li R-t3 abi-immediate-false))
      (emit! (list 'add R-t0 R-t0 R-t3)))

    (define (emit-sc-prim op dst args)
      (define argc (vector-length args))
      (define (expect-arity n)
        (unless (= argc n)
          (error 'rv64-scheme-codegen "~a expects ~a operands, got ~a" op n argc)))
      (case op
        [(cons)
         (expect-arity 2)
         (define a0 (vector-ref args 0))
         (define a1 (vector-ref args 1))
         (define size abi-pair-size)
         (define header
           (abi-make-object-header size (abi-type-code 'pair) 0 0))
         (define ok-l (fresh-label 'cons-ok))
         (emit! (list 'li R-t1 size))
         (emit! (list 'add R-t0 R-ap R-t1))
         (emit! (branch-form 'bgeu R-lim R-t0 ok-l))
         (emit-size-check-fail!)
         (emit! (list 'label ok-l))
         (emit! (list 'li R-t1 header))
         (emit! (list 'sd 0 R-ap R-t1))
         (emit! (list 'ld R-t1 R-sfp (slot-off a0)))
         (emit! (list 'sd abi-pair-car-offset R-ap R-t1))
         (emit! (list 'ld R-t1 R-sfp (slot-off a1)))
         (emit! (list 'sd abi-pair-cdr-offset R-ap R-t1))
         (emit! (list 'addi R-t1 R-ap 0))
         (emit! (list 'sd (slot-off dst) R-sfp R-t1))
         (emit! (list 'addi R-ap R-t0 0))]
        [(car cdr)
         (expect-arity 1)
         (define a0 (vector-ref args 0))
         (define offset (if (eq? op 'car)
                            abi-pair-car-offset
                            abi-pair-cdr-offset))
         (emit! (list 'ld R-t0 R-sfp (slot-off a0)))
         (emit! (list 'ld R-t0 R-t0 offset))
         (emit-store dst)]
        [(pair?)
         (expect-arity 1)
         (define a0 (vector-ref args 0))
         (define ptr-l (fresh-label 'pair-ptr))
         (define hit-l (fresh-label 'pair-hit))
         (define end-l (fresh-label 'pair-end))
         (emit! (list 'ld R-t0 R-sfp (slot-off a0)))
         (emit! (list 'li R-t2 abi-tag-mask))
         (emit! (list 'and R-t1 R-t0 R-t2))
         (emit! (branch-form 'beq R-t1 R-zero ptr-l))
         (emit! (list 'li R-t0 abi-immediate-false))
         ;; R-t0 carries the result across the jump: use R-t3 as jump scratch.
         (emit! (jump-form end-l R-t3))
         (emit! (list 'label ptr-l))
         (emit! (list 'ld R-t1 R-t0 0))
         (emit! (list 'li R-t2 abi-object-header-type-shift))
         (emit! (list 'srl R-t1 R-t1 R-t2))
         (emit! (list 'li R-t2 abi-object-header-type-mask))
         (emit! (list 'and R-t1 R-t1 R-t2))
         (emit! (list 'li R-t2 (abi-type-code 'pair)))
         (emit! (branch-form 'beq R-t1 R-t2 hit-l))
         (emit! (list 'li R-t0 abi-immediate-false))
         (emit! (jump-form end-l R-t3))
         (emit! (list 'label hit-l))
         (emit! (list 'li R-t0 abi-immediate-true))
         (emit! (list 'label end-l))
         (emit-store dst)]
        [(null? eq?)
         (expect-arity (if (eq? op 'null?) 1 2))
         (define a0 (vector-ref args 0))
         (emit! (list 'ld R-t0 R-sfp (slot-off a0)))
         (if (eq? op 'null?)
             (emit! (list 'li R-t1 abi-immediate-null))
             (begin
               (emit! (list 'ld R-t1 R-sfp (slot-off (vector-ref args 1))))))
         (emit! (list 'sub R-t0 R-t0 R-t1))
         (emit! (list 'sltiu R-t0 R-t0 1))
         (emit-bool-from-01!)
         (emit-store dst)]
        [(+ - * = < <= > >=)
         (expect-arity 2)
         (define a0 (vector-ref args 0))
         (define a1 (vector-ref args 1))
         (emit! (list 'ld R-t0 R-sfp (slot-off a0)))
         (emit! (list 'ld R-t1 R-sfp (slot-off a1)))
         (emit! (list 'li R-t2 abi-tag-bits))
         (emit! (list 'sra R-t0 R-t0 R-t2))
         (emit! (list 'sra R-t1 R-t1 R-t2))
         (cond
           [(memq op '(+ - *))
            (emit! (list (case op [(+) 'add] [(-) 'sub] [(*) 'mul])
                         R-t0 R-t0 R-t1))
            (emit! (list 'li R-t2 abi-tag-bits))
            (emit! (list 'sll R-t0 R-t0 R-t2))
            (emit! (list 'li R-t3 abi-tag-fixnum))
            (emit! (list 'or R-t0 R-t0 R-t3))]
           [else
            (case op
              [(=) (emit! (list 'sub R-t0 R-t0 R-t1))
                   (emit! (list 'sltiu R-t0 R-t0 1))]
              [(<) (emit! (list 'slt R-t0 R-t0 R-t1))]
              [(<=) (emit! (list 'slt R-t2 R-t1 R-t0))
                    (emit! (list 'xori R-t0 R-t2 1))]
              [(>) (emit! (list 'slt R-t0 R-t1 R-t0))]
              [(>=) (emit! (list 'slt R-t2 R-t0 R-t1))
                    (emit! (list 'xori R-t0 R-t2 1))])
            (emit-bool-from-01!)])
         (emit-store dst)]
        [else
         (error 'rv64-scheme-codegen "unsupported scheme primitive ~a" op)]))

    (emit! (list 'label (entry-label name)))
    (for ([inst (in-vector body)]
          [idx (in-naturals)])
      (match inst
        [(mir-label l)
         (emit! (list 'label l))]
        [(mir-const dst value)
         (emit! (list 'li R-t0 value))
         (emit-store dst)]
        [(mir-copy dst src)
         (define dst* (slot-off dst))
         (define src* (slot-off src))
         (unless (= dst* src*)
           (emit! (list 'ld R-t0 R-sfp src*))
           (emit! (list 'sd dst* R-sfp R-t0)))]
        [(mir-global-load dst gid)
         (emit! (list 'la-pcrel R-t0 (sc-global-chain gid)))
         (emit! (list 'ld R-t0 R-t0 0))
         (emit-store dst)]
        [(mir-global-store gid src)
         (emit! (list 'ld R-t0 R-sfp (slot-off src)))
         (emit! (list 'la-pcrel R-t1 (sc-global-chain gid)))
         (emit! (list 'sd 0 R-t1 R-t0))]
        [(mir-object-load dst base offset)
         (emit! (list 'ld R-t0 R-sfp (slot-off base)))
         (emit! (list 'ld R-t0 R-t0 offset))
         (emit-store dst)]
        [(mir-closure-alloc dst fn-name free-slots)
         (define nfree (vector-length free-slots))
         (define size (+ abi-closure-header-size
                         (* riscv64-word-bytes nfree)))
         (define header
           (abi-make-object-header size (abi-type-code 'closure) 0 0))
         (define ok-l (fresh-label 'alloc-ok))
         (emit! (list 'li R-t1 size))
         (emit! (list 'add R-t0 R-ap R-t1))
         (emit! (branch-form 'bgeu R-lim R-t0 ok-l))
         (emit-size-check-fail!)
         (emit! (list 'label ok-l))
         (emit! (list 'li R-t1 header))
         (emit! (list 'sd 0 R-ap R-t1))
         (emit! (list 'la-pcrel R-t1 (list 'code_desc fn-name)))
         (emit! (list 'sd abi-closure-code-desc-offset R-ap R-t1))
         (for ([fv (in-vector free-slots)] [i (in-naturals)])
           (emit! (list 'ld R-t1 R-sfp (slot-off fv)))
           (emit! (list 'sd (+ abi-closure-free-offset
                               (* riscv64-word-bytes i))
                        R-ap R-t1)))
         (emit! (list 'addi R-t1 R-ap 0))
         (emit! (list 'sd (slot-off dst) R-sfp R-t1))
         (emit! (list 'addi R-ap R-t0 0))]
        [(mir-sc-prim op dst args)
         (emit-sc-prim op dst args)]
        [(mir-branch cond a b target)
         (define ra (if (eq? a 'zero)
                        R-zero
                        (begin (emit! (list 'ld R-t0 R-sfp (slot-off a))) R-t0)))
         (define rb (if (eq? b 'zero)
                        R-zero
                        (begin (emit! (list 'ld R-t1 R-sfp (slot-off b))) R-t1)))
         (emit! (branch-form cond ra rb target))]
        [(mir-jump target)
         (emit! (jump-form target))]
        [(mir-return value)
         (if value
             (emit! (list 'ld R-rv R-sfp (slot-off value)))
             (emit! (list 'li R-rv 0)))
         (emit! (jump-form exit-label))]
        [(mir-call dst callee args)
         (define callee-frame-size (hash-ref frame-sizes callee))
         (define ret-l (fresh-label 'ret))
         (define overflow-l (fresh-label 'ovf))
         (define cont-l (fresh-label 'ovfc))
         (emit! (list 'li R-t3 frame-size))
         (emit! (list 'add R-t2 R-sfp R-t3))
         (emit! (list 'li R-t3 callee-frame-size))
         (emit! (list 'add R-t4 R-t2 R-t3))
         (emit! (branch-form 'blt R-slim R-t4 overflow-l))
         (emit! (list 'la-pcrel R-t0 (label-ref ret-l)))
         (emit! (list 'sd abi-frame-return-offset R-t2 R-t0))
         (emit! (list 'sub R-t1 R-sfp R-seg))
         (emit! (list 'sd abi-frame-parent-offset R-t2 R-t1))
         (for ([arg (in-vector args)] [i (in-naturals)])
           (emit! (list 'ld R-t0 R-sfp (slot-off arg)))
           (emit! (list 'sd (frame-param-offset i) R-t2 R-t0)))
         (emit! (list 'addi R-sfp R-t2 0))
         (emit! (jump-form (entry-label callee)))
         (emit! (list 'label ret-l))
         (set! code-map-rev
               (cons (make-code-map-entry
                      ret-l
                      (or (mir-analysis-safepoint-live-slots analysis idx) '()))
                     code-map-rev))
         (emit! (list 'sd (slot-off dst) R-sfp R-rv))
         (defer-stub!
          (lambda ()
            (emit! (list 'label overflow-l))
            (emit! (list 'la-pcrel R-t4 (label-ref cont-l)))
            (emit! (jump-form overflow-helper-label))
            (emit! (list 'label cont-l))
            (emit! (list 'addi R-t2 R-t1 0))
            (emit-overflow-header! R-t2 ret-l)
            (emit! (list 'addi R-seg R-t2 0))
            (emit! (list 'li R-t0 rv64-segment-size))
            (emit! (list 'add R-slim R-t2 R-t0))
            (emit! (list 'li R-t3 abi-segment-first-frame-offset))
            (emit! (list 'add R-t3 R-t2 R-t3))
            (emit! (list 'la-pcrel R-t0 (label-ref ret-l)))
            (emit! (list 'sd abi-frame-return-offset R-t3 R-t0))
            (emit! (list 'sd abi-frame-parent-offset R-t3 R-zero))
            (for ([arg (in-vector args)] [i (in-naturals)])
              (emit! (list 'ld R-t0 R-sfp (slot-off arg)))
              (emit! (list 'sd (frame-param-offset i) R-t3 R-t0)))
            (emit! (list 'addi R-sfp R-t3 0))
            (emit! (jump-form (entry-label callee)))))]
        [(mir-call-indirect dst callee args)
         (define argc (vector-length args))
         (define ret-l (fresh-label 'ret))
         (define overflow-l (fresh-label 'ovf))
         (define cont-l (fresh-label 'ovfc))
         ;; R-t5 = closure pointer, R-t6 = entry address (both survive leaf
         ;; segment allocator in overflow path)
         (emit! (list 'ld R-t5 R-sfp (slot-off callee)))
         (emit! (list 'ld R-t6 R-t5 abi-closure-code-desc-offset))
         (emit! (list 'ld R-t3 R-t6 abi-code-desc-frame-size-offset))
         (emit! (list 'ld R-t6 R-t6 abi-code-desc-entry-offset))
         (emit! (list 'li R-t2 frame-size))
         (emit! (list 'add R-t2 R-sfp R-t2))
         (emit! (list 'add R-t4 R-t2 R-t3))
         (emit! (branch-form 'blt R-slim R-t4 overflow-l))
         (emit! (list 'la-pcrel R-t0 (label-ref ret-l)))
         (emit! (list 'sd abi-frame-return-offset R-t2 R-t0))
         (emit! (list 'sub R-t1 R-sfp R-seg))
         (emit! (list 'sd abi-frame-parent-offset R-t2 R-t1))
         (for ([arg (in-vector args)] [i (in-naturals)])
           (emit! (list 'ld R-t0 R-sfp (slot-off arg)))
           (emit! (list 'sd (frame-param-offset i) R-t2 R-t0)))
         ;; hidden closure-self slot at index argc
         (emit! (list 'addi R-t0 R-t5 0))
         (emit! (list 'sd (frame-param-offset argc) R-t2 R-t0))
         (emit! (list 'addi R-sfp R-t2 0))
         (emit! (list 'jalr R-zero R-t6 0))
         (emit! (list 'label ret-l))
         (set! code-map-rev
               (cons (make-code-map-entry
                      ret-l
                      (or (mir-analysis-safepoint-live-slots analysis idx) '()))
                     code-map-rev))
         (emit! (list 'sd (slot-off dst) R-sfp R-rv))
         (defer-stub!
          (lambda ()
            (emit! (list 'label overflow-l))
            (emit! (list 'la-pcrel R-t4 (label-ref cont-l)))
            (emit! (jump-form overflow-helper-label))
            (emit! (list 'label cont-l))
            ;; new segment base in R-t1; R-t5 closure and R-t6 entry survive
            (emit! (list 'addi R-t2 R-t1 0))
            (emit-overflow-header! R-t2 ret-l)
            (emit! (list 'addi R-seg R-t2 0))
            (emit! (list 'li R-t0 rv64-segment-size))
            (emit! (list 'add R-slim R-t2 R-t0))
            (emit! (list 'li R-t3 abi-segment-first-frame-offset))
            (emit! (list 'add R-t3 R-t2 R-t3))
            (emit! (list 'la-pcrel R-t0 (label-ref ret-l)))
            (emit! (list 'sd abi-frame-return-offset R-t3 R-t0))
            (emit! (list 'sd abi-frame-parent-offset R-t3 R-zero))
            (for ([arg (in-vector args)] [i (in-naturals)])
              (emit! (list 'ld R-t0 R-sfp (slot-off arg)))
              (emit! (list 'sd (frame-param-offset i) R-t3 R-t0)))
            (emit! (list 'addi R-t0 R-t5 0))
            (emit! (list 'sd (frame-param-offset argc) R-t3 R-t0))
            (emit! (list 'addi R-sfp R-t3 0))
            (emit! (list 'jalr R-zero R-t6 0))))]
        [_
         (error 'rv64-scheme-codegen "unsupported MIR instruction ~s" inst)]))

    (for ([thunk (in-list (reverse deferred-stubs-rev))])
      (thunk))
    (emit! (list 'label exit-label))
    (emit! (list 'ld R-t0 R-sfp abi-frame-return-offset))
    (emit! (list 'ld R-t1 R-sfp abi-frame-parent-offset))
    (emit! (branch-form 'beq R-t1 R-zero underflow-label))
    (emit! (list 'add R-sfp R-seg R-t1))
    (emit! (list 'jalr R-zero R-t0 0))
    (define fd (frame-desc-from-slot-classes frame-size nparams slot-classes))
    (values (append* (reverse out-rev))
            (make-code-desc name (entry-label name) fd 0
                            (reverse code-map-rev))))

  (define fn-emits
    (for/list ([f (in-vector functions)])
      (call-with-values (lambda () (emit-fn f)) list)))
  (define body-items
    (append* (for/list ([e (in-list fn-emits)]) (car e))))
  (define code-descs
    (for/list ([e (in-list fn-emits)]) (cadr e)))
  (define rodata-items
    (append
     (append* (for/list ([cd (in-list code-descs)]) (code-desc->rich-data cd)))
     (builtin-type-desc->rich-data)))
  (define rodata-labels
    (append
     (append* (for/list ([cd (in-list code-descs)]) (code-desc->labels cd)))
     (builtin-type-desc-labels)))

  ;; scheme globals: all initialized to undefined immediate in data; module init
  ;; assigns real values in source order.
  (define data-rich-rev '())
  (define data-label-rev '())
  (for ([g (in-vector (sc-program-globals program))])
    (define chain (sc-global-chain (sc-global-id g)))
    (set! data-label-rev (cons chain data-label-rev))
    (set! data-rich-rev
          (cons (list 'b64 abi-immediate-undefined)
                (cons (cons 'label chain)
                      (cons (list 'align 8) data-rich-rev)))))
  (define cursor-chain (segment-cursor-chain))
  (define bss-items
    (list (cons 'label cursor-chain) (list 'reserve 8)))
  (define data-rich-data (reverse data-rich-rev))
  (define data-labels (reverse data-label-rev))
  (define bss-labels (list cursor-chain))

  (define stack-addr rv64-boot-stack-address)
  (define stack-limit rv64-boot-stack-limit)
  (define boot-items
    `((label ,boot-label)
      (li ,R-t0 ,stack-addr)
      (sd ,abi-segment-link-offset ,R-t0 ,R-zero)
      (sd ,abi-segment-owner-offset ,R-t0 ,R-zero)
      (li ,R-t1 ,stack-limit)
      (sd ,abi-segment-limit-offset ,R-t0 ,R-t1)
      (sd ,abi-segment-used-offset ,R-t0 ,R-zero)
      (li ,R-t1 ,abi-segment-flag-bottom)
      (sd ,abi-segment-flags-offset ,R-t0 ,R-t1)
      (sd ,abi-segment-ur-ret-addr-offset ,R-t0 ,R-zero)
      (sd ,abi-segment-ur-parent-sfp-offset ,R-t0 ,R-zero)
      (sd ,abi-segment-reserved-offset ,R-t0 ,R-zero)
      (la-pcrel ,R-t2 ,(label-ref halt-label))
      (sd ,rv64-boot-first-frame-offset ,R-t0 ,R-t2)
      (sd ,rv64-boot-first-frame-parent-offset ,R-t0 ,R-zero)
      (sd ,rv64-boot-initial-sfp-offset ,R-t0 ,R-t2)
      (li ,R-t1 ,rv64-boot-first-frame-offset)
      (sd ,rv64-boot-initial-parent-sfp-offset ,R-t0 ,R-t1)
      (addi ,R-seg ,R-t0 0)
      (li ,R-t1 ,stack-limit)
      (add ,R-slim ,R-seg ,R-t1)
      (addi ,R-sfp ,R-t0 ,rv64-boot-initial-sfp-offset)
      (li ,R-ctx 0)
      (li ,R-ap ,rv64-scheme-heap-start)
      (li ,R-lim ,rv64-scheme-heap-end)
      (li ,R-t0 ,rv64-segment-arena-start)
      (la-pcrel ,R-t1 (rt_runtime segment_cursor))
      (sd 0 ,R-t1 ,R-t0)
      ,(jump-form (entry-label entry-name))))

  (define halt-items
    `((label ,halt-label)
      (li ,R-t0 ,rv64-boot-trap-address)
      (li ,R-t1 16)
      (sll ,R-t2 ,R-rv ,R-t1)
      (li ,R-t3 ,rv64-boot-trap-magic)
      (or ,R-t2 ,R-t2 ,R-t3)
      (sw 0 ,R-t0 ,R-t2)
      ,(jump-form halt-label)))

  (define overflow-ok-l 'rt_stack_overflow_ok)
  (define overflow-helper-items
    `((label ,overflow-helper-label)
      (la-pcrel ,R-t0 (rt_runtime segment_cursor))
      (ld ,R-t0 ,R-t0 0)
      (li ,R-t2 ,rv64-segment-size)
      (add ,R-t3 ,R-t0 ,R-t2)
      (li ,R-t1 ,rv64-segment-arena-end)
      ,(branch-form 'bgeu R-t1 R-t3 overflow-ok-l)
      (li ,R-rv 255)
      ,(jump-form halt-label)
      (label ,overflow-ok-l)
      (la-pcrel ,R-t1 (rt_runtime segment_cursor))
      (sd 0 ,R-t1 ,R-t3)
      (addi ,R-t1 ,R-t0 0)
      (jalr ,R-zero ,R-t4 0)))

  (define underflow-helper-items
    `((label ,underflow-label)
      (ld ,R-t0 ,R-seg ,abi-segment-link-offset)
      (ld ,R-t2 ,R-seg ,abi-segment-ur-ret-addr-offset)
      (ld ,R-t3 ,R-seg ,abi-segment-ur-parent-sfp-offset)
      (addi ,R-seg ,R-t0 0)
      (ld ,R-t4 ,R-seg ,abi-segment-limit-offset)
      (add ,R-slim ,R-seg ,R-t4)
      (add ,R-sfp ,R-t0 ,R-t3)
      (jalr ,R-zero ,R-t2 0)))

  (define program-items
    (append boot-items body-items halt-items
            overflow-helper-items underflow-helper-items))
  (define defined-labels
    (for/list ([item (in-list program-items)]
               #:when (and (pair? item) (eq? (car item) 'label)))
      (cadr item)))
  (asm-program program-items rodata-items defined-labels rodata-labels
               data-rich-data data-labels bss-items bss-labels))

(define (compile-scheme-program program)
  (rv64-image-bytes (compile-scheme-program/asm program)))
