#lang racket/base

;; RV64 backend: rt AST -> explicit rv64 MIR -> slot allocation -> assembly.
;;
;; Frame capacity and slot classes come from MIR liveness/allocation, not AST
;; estimates.  Codegen consumes only MIR instructions and the analysis result;
;; it never allocates ad-hoc temporary slots.

(provide compile-rt-program
         compile-rt-program/asm
         rv64-image-bytes
         asm-program?)

(require racket/list
         racket/match
         racket/vector
         "../../abi/api.rkt"
         "../../lang/rt/ast.rkt"
         "../../lang/rt/types.rkt"
         "asm.rkt"
         "target.rkt"
         "layout.rkt"
         "frame.rkt"
         "metadata.rkt"
         "runtime-abi.rkt"
         "mir.rkt"
         "liveness.rkt"
         "jump.rkt"
         "image.rkt")

(define (label-ref name) (list name))
(define (global-chain name) (list 'rt_global name))
(define (segment-cursor-chain) (list 'rt_runtime 'segment_cursor))

(define (global-literal g)
  (define init (rt-global-init g))
  (cond
    [(rt-int? init) (cons #t (rt-int-value init))]
    [(rt-bool? init) (cons #t (if (rt-bool-value init) 1 0))]
    [(rt-void? init) (cons #t 0)]
    [else (cons #f 0)]))

(define (make-module-init-fn m)
  (define gs (rt-module-globals m))
  (define body
    (vector-append
     (for/vector ([g (in-vector gs)]
                  #:unless (car (global-literal g)))
       (rt-global-set! (rt-global-name g)
                       (rt-global-init g)
                       (rt-global-type g)))
     (vector (rt-return #f))))
  (rt-function (rt-module-init-name m) #() 'void body))

;; ---------------------------------------------------------------------------
;; assembly emission from MIR

(define (compile-rt-program/asm program)
  (define user-functions (rt-program-functions program))
  (define entry-name (rt-program-entry program))
  (define entry-fn
    (for/first ([f (in-vector user-functions)]
                #:when (eq? (rt-function-name f) entry-name))
      f))
  (unless entry-fn
    (error 'rv64-codegen "entry function ~a not found" entry-name))
  (when (> (vector-length (rt-function-params entry-fn)) 0)
    (error 'rv64-codegen "entry function ~a must not take parameters in v0"
           entry-name))
  (define entry-ret (rt-function-ret entry-fn))
  (define modules (rt-program-modules program))
  (define init-functions
    (for/vector ([m (in-vector modules)]) (make-module-init-fn m)))
  (define start-name '%rt-start)
  (define init-calls
    (for/vector ([m (in-vector modules)])
      (rt-call (rt-module-init-name m) #() 'void)))
  (define entry-call (rt-call entry-name #() entry-ret))
  (define wrapper-body
    (if (eq? entry-ret 'void)
        (vector-append init-calls (vector entry-call (rt-return #f)))
        (vector-append init-calls (vector (rt-return entry-call)))))
  (define wrapper-fn (rt-function start-name #() entry-ret wrapper-body))
  (define lowered-program
    (rt-program entry-name
                (vector-append user-functions
                               init-functions
                               (vector wrapper-fn))
                (rt-program-globals program)
                modules))
  (define mir (lower-rt-program lowered-program))
  (define functions (mir-program-functions mir))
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
      (error 'rv64-codegen
             "function ~a frame size ~a exceeds segment capacity ~a"
             fname fsize max-segment-frame)))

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
    (define ret-counter 0)
    (define deferred-stubs-rev '())
    (define (fresh-label tag)
      (define l (string->symbol (format "rt_~a_~a_~a" name tag ret-counter)))
      (set! ret-counter (add1 ret-counter))
      l)
    (define (fresh-ret-label!) (fresh-label 'ret))
    (define (defer-stub! thunk)
      (set! deferred-stubs-rev (cons thunk deferred-stubs-rev)))
    (define (slot-off v)
      (frame-slot-offset (vector-ref alloc v)))
    (define (emit-load reg operand)
      (cond
        [(eq? operand 'zero) (emit! (list 'addi reg R-zero 0))]
        [else (emit! (list 'ld reg R-sfp (slot-off operand)))]))
    (define (operand-register reg operand)
      (if (eq? operand 'zero)
          R-zero
          (begin
            (emit! (list 'ld reg R-sfp (slot-off operand)))
            reg)))
    (define (emit-store dst)
      (emit! (list 'sd (slot-off dst) R-sfp R-t0)))
    (define (normalize-int-result! type)
      (case type
        [(s8)
         (emit! (list 'slli R-t0 R-t0 56))
         (emit! (list 'srai R-t0 R-t0 56))]
        [(s16)
         (emit! (list 'slli R-t0 R-t0 48))
         (emit! (list 'srai R-t0 R-t0 48))]
        [(s32)
         (emit! (list 'slli R-t0 R-t0 32))
         (emit! (list 'srai R-t0 R-t0 32))]
        [(b8)
         (emit! (list 'slli R-t0 R-t0 56))
         (emit! (list 'srli R-t0 R-t0 56))]
        [(b16)
         (emit! (list 'slli R-t0 R-t0 48))
         (emit! (list 'srli R-t0 R-t0 48))]
        [(b32)
         (emit! (list 'slli R-t0 R-t0 32))
         (emit! (list 'srli R-t0 R-t0 32))]
        [else (void)]))

    (define (normalize-shift-count! type)
      (define w (rt-int-width type))
      (when (and w (< w 64))
        (emit! (list 'li R-t3 (sub1 w)))
        (emit! (list 'and R-t1 R-t1 R-t3))))

    (define (emit-unop op type)
      (case op
        [(neg) (emit! (list 'sub R-t0 R-zero R-t0))
               (normalize-int-result! type)]
        [(lnot) (emit! (list 'xori R-t0 R-t0 1))]
        [(bnot) (emit! (list 'xori R-t0 R-t0 -1))
                (normalize-int-result! type)]
        [else (error 'rv64-codegen "unsupported unary primitive ~a" op)]))
    (define (emit-binop op type)
      (define unsigned? (rt-unsigned-int-type? type))
      (when (memq op '(shl shr sar))
        (normalize-shift-count! type))
      (case op
        [(+) (emit! (list 'add R-t0 R-t0 R-t1))]
        [(-) (emit! (list 'sub R-t0 R-t0 R-t1))]
        [(*) (emit! (list 'mul R-t0 R-t0 R-t1))]
        [(/) (emit! (list (if unsigned? 'divu 'div) R-t0 R-t0 R-t1))]
        [(rem) (emit! (list (if unsigned? 'remu 'rem) R-t0 R-t0 R-t1))]
        [(band land) (emit! (list 'and R-t0 R-t0 R-t1))]
        [(bor lor) (emit! (list 'or R-t0 R-t0 R-t1))]
        [(bxor) (emit! (list 'xor R-t0 R-t0 R-t1))]
        [(=) (emit! (list 'sub R-t0 R-t0 R-t1))
             (emit! (list 'sltiu R-t0 R-t0 1))]
        [(!=) (emit! (list 'sub R-t0 R-t0 R-t1))
              (emit! (list 'sltu R-t0 R-zero R-t0))]
        [(<) (emit! (list (if unsigned? 'sltu 'slt) R-t0 R-t0 R-t1))]
        [(<=) (emit! (list (if unsigned? 'sltu 'slt) R-t2 R-t1 R-t0))
              (emit! (list 'xori R-t0 R-t2 1))]
        [(>) (emit! (list (if unsigned? 'sltu 'slt) R-t0 R-t1 R-t0))]
        [(>=) (emit! (list (if unsigned? 'sltu 'slt) R-t2 R-t0 R-t1))
              (emit! (list 'xori R-t0 R-t2 1))]
        [(shl) (emit! (list 'sll R-t0 R-t0 R-t1))]
        [(shr) (emit! (list 'srl R-t0 R-t0 R-t1))]
        [(sar) (emit! (list 'sra R-t0 R-t0 R-t1))]
        [else (error 'rv64-codegen "unsupported binary primitive ~a" op)])
      (when (memq op '(+ - * / rem band bor bxor shl shr sar))
        (normalize-int-result! type)))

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
        [(mir-unop op type dst src)
         (emit-load R-t0 src)
         (emit-unop op type)
         (emit-store dst)]
        [(mir-binop op type dst a b)
         (emit-load R-t0 a)
         (emit-load R-t1 b)
         (emit-binop op type)
         (emit-store dst)]
        [(mir-global-load dst name)
         (emit! (list 'la-pcrel R-t0 (global-chain name)))
         (emit! (list 'ld R-t0 R-t0 0))
         (emit-store dst)]
        [(mir-global-store name src)
         (emit-load R-t0 src)
         (emit! (list 'la-pcrel R-t1 (global-chain name)))
         (emit! (list 'sd 0 R-t1 R-t0))]
        [(mir-branch cond a b target)
         (define ra (operand-register R-t0 a))
         (define rb (operand-register R-t1 b))
         (emit! (branch-form cond ra rb target))]
        [(mir-jump target)
         (emit! (jump-form target))]
        [(mir-return value)
         (if value
             (emit! (list 'ld R-rv R-sfp (slot-off value)))
             (emit! (list 'li R-rv 0)))
         (emit! (jump-form exit-label))]
        [(mir-tailcall callee args)
         (define callee-frame-size (hash-ref frame-sizes callee))
         (define overflow-l (fresh-label 'ovf))
         (define cont-l (fresh-label 'ovfc))
         (define edge-l (fresh-label 'ovfe))
         (define join-l (fresh-label 'ovfj))
         (emit! (list 'li R-t3 callee-frame-size))
         (emit! (list 'add R-t4 R-sfp R-t3))
         (emit! (branch-form 'blt R-slim R-t4 overflow-l))
         (for ([arg (in-vector args)] [i (in-naturals)])
           (emit! (list 'ld R-t0 R-sfp (slot-off arg)))
           (emit! (list 'sd (frame-param-offset i) R-sfp R-t0)))
         (emit! (jump-form (entry-label callee)))
         (defer-stub!
          (lambda ()
            (emit! (list 'label overflow-l))
            (emit! (list 'la-pcrel R-t4 (label-ref cont-l)))
            (emit! (jump-form (runtime-label 'stack-overflow)))
            (emit! (list 'label cont-l))
            ;; R-t1 = new segment base from leaf allocator
            (emit! (list 'addi R-t2 R-t1 0))
            ;; effective continuation of a tail call:
            ;; normal frame uses SFP[0]/SFP[1]; first frame of a non-bottom
            ;; segment (parent offset 0) inherits segment underflow record.
            (emit! (list 'ld R-t0 R-sfp abi-frame-parent-offset))
            (emit! (branch-form 'beq R-t0 R-zero edge-l))
            (emit! (list 'addi R-t4 R-seg 0))
            (emit! (list 'ld R-t3 R-sfp abi-frame-return-offset))
            (emit! (jump-form join-l))
            (emit! (list 'label edge-l))
            (emit! (list 'ld R-t4 R-seg abi-segment-link-offset))
            (emit! (list 'ld R-t3 R-seg abi-segment-ur-ret-addr-offset))
            (emit! (list 'ld R-t0 R-seg abi-segment-ur-parent-sfp-offset))
            (emit! (list 'label join-l))
            ;; t2=newseg, t3=return addr, t0=parent-sfp, t4=parent-seg
            (emit! (list 'sd abi-segment-link-offset R-t2 R-t4))
            (emit! (list 'sd abi-segment-owner-offset R-t2 R-zero))
            (emit! (list 'li R-t1 rv64-segment-size))
            (emit! (list 'sd abi-segment-limit-offset R-t2 R-t1))
            (emit! (list 'sd abi-segment-used-offset R-t2 R-zero))
            (emit! (list 'sd abi-segment-flags-offset R-t2 R-zero))
            (emit! (list 'sd abi-segment-ur-ret-addr-offset R-t2 R-t3))
            (emit! (list 'sd abi-segment-ur-parent-sfp-offset R-t2 R-t0))
            (emit! (list 'sd abi-segment-reserved-offset R-t2 R-zero))
            (emit! (list 'addi R-seg R-t2 0))
            (emit! (list 'li R-t1 rv64-segment-size))
            (emit! (list 'add R-slim R-t2 R-t1))
            (emit! (list 'li R-t1 abi-segment-first-frame-offset))
            (emit! (list 'add R-t1 R-t2 R-t1))
            (emit! (list 'sd abi-frame-return-offset R-t1 R-t3))
            (emit! (list 'sd abi-frame-parent-offset R-t1 R-zero))
            (for ([arg (in-vector args)] [i (in-naturals)])
              (emit! (list 'ld R-t0 R-sfp (slot-off arg)))
              (emit! (list 'sd (frame-param-offset i) R-t1 R-t0)))
            (emit! (list 'addi R-sfp R-t1 0))
            (emit! (jump-form (entry-label callee)))))]
        [(mir-call dst callee args)
         (define callee-frame-size (hash-ref frame-sizes callee))
         (define ret-l (fresh-ret-label!))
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
            (emit! (jump-form (runtime-label 'stack-overflow)))
            (emit! (list 'label cont-l))
            ;; R-t1 = new segment base; R-sfp/R-seg still point at caller.
            (emit! (list 'addi R-t2 R-t1 0))
            (emit! (list 'sd abi-segment-link-offset R-t2 R-seg))
            (emit! (list 'sd abi-segment-owner-offset R-t2 R-zero))
            (emit! (list 'li R-t0 rv64-segment-size))
            (emit! (list 'sd abi-segment-limit-offset R-t2 R-t0))
            (emit! (list 'sd abi-segment-used-offset R-t2 R-zero))
            (emit! (list 'sd abi-segment-flags-offset R-t2 R-zero))
            (emit! (list 'la-pcrel R-t0 (label-ref ret-l)))
            (emit! (list 'sd abi-segment-ur-ret-addr-offset R-t2 R-t0))
            (emit! (list 'sub R-t0 R-sfp R-seg))
            (emit! (list 'sd abi-segment-ur-parent-sfp-offset R-t2 R-t0))
            (emit! (list 'sd abi-segment-reserved-offset R-t2 R-zero))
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
            (emit! (jump-form (entry-label callee)))))]))

    (for ([thunk (in-list (reverse deferred-stubs-rev))])
      (thunk))
    (emit! (list 'label exit-label))
    (emit! (list 'ld R-t0 R-sfp abi-frame-return-offset))
    (emit! (list 'ld R-t1 R-sfp abi-frame-parent-offset))
    (emit! (branch-form 'beq R-t1 R-zero (runtime-label 'stack-underflow)))
    (emit! (list 'add R-sfp R-seg R-t1))
    (emit! (list 'jalr R-zero R-t0 0))
    (define fd (frame-desc-from-slot-classes frame-size nparams slot-classes))
    (values (append* (reverse out-rev))
            (make-code-desc name (entry-label name) fd 0
                            (reverse code-map-rev))))

  (define boot-label (runtime-label 'boot))
  (define halt-label (runtime-label 'halt))
  (define stack-fail-label (runtime-label 'stack-overflow))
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

  (define global-defs (rt-program-globals program))
  (define data-rich-rev '())
  (define data-label-rev '())
  (define bss-item-rev '())
  (define bss-label-rev '())
  (for ([g (in-vector global-defs)])
    (define lit (global-literal g))
    (define chain (global-chain (rt-global-name g)))
    (if (and (car lit) (not (zero? (cdr lit))))
        (begin
          (set! data-label-rev (cons chain data-label-rev))
          (set! data-rich-rev
                (cons (list 'b64 (cdr lit))
                      (cons (cons 'label chain)
                            (cons (list 'align 8) data-rich-rev)))))
        (begin
          (set! bss-label-rev (cons chain bss-label-rev))
          (set! bss-item-rev
                (cons (list 'reserve 8)
                      (cons (cons 'label chain) bss-item-rev))))))
  ;; runtime-owned bss slot: segment arena bump cursor
  (define cursor-chain (segment-cursor-chain))
  (set! bss-label-rev (cons cursor-chain bss-label-rev))
  (set! bss-item-rev
        (cons (list 'reserve 8)
              (cons (cons 'label cursor-chain) bss-item-rev)))
  (define data-rich-data (reverse data-rich-rev))
  (define data-labels (reverse data-label-rev))
  (define bss-items (reverse bss-item-rev))
  (define bss-labels (reverse bss-label-rev))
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
      (li ,R-t0 ,rv64-segment-arena-start)
      (la-pcrel ,R-t1 (rt_runtime segment_cursor))
      (sd 0 ,R-t1 ,R-t0)
      ,(jump-form (entry-label start-name))))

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
  (define underflow-label (runtime-label 'stack-underflow))
  ;; Leaf allocator adapter: allocates one segment from the fixed arena and
  ;; returns its base in R-t1, returning to caller via R-t4.  Segment header
  ;; ur fields are filled by each call-site continuation.
  (define overflow-helper-items
    `((label ,stack-fail-label)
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

(define (compile-rt-program program)
  (rv64-image-bytes (compile-rt-program/asm program)))
