#lang racket/base

;; RV64 backend for the rt struct AST.
;;
;; Frame layout lives in layout.rkt, the asm-item container in asm.rkt, and
;; flat image assembly in image.rkt.  This module lowers AST expressions to
;; assembly items; it depends only on the rt AST (not the parser/checker).

(provide compile-rt-program
         compile-rt-program/asm
         rv64-image-bytes
         asm-program?)

(require racket/list
         racket/match
         racket/vector
         "../../abi/api.rkt"
         "../../lang/rt/ast.rkt"
         "asm.rkt"
         "target.rkt"
         "layout.rkt"
         "frame.rkt"
         "metadata.rkt"
         "runtime-abi.rkt"
         "liveness.rkt"
         "jump.rkt"
         "image.rkt")

(define (label-ref name) (list name))

;; ---------------------------------------------------------------------------
;; assembly emission

(define (compile-rt-program/asm program)
  (define functions (rt-program-functions program))
  (define entry-name (rt-program-entry program))
  (define fn-table
    (for/hash ([f (in-vector functions)])
      (values (rt-function-name f) f)))
  (define layouts
    (for/hash ([f (in-vector functions)])
      (values (rt-function-name f) (function-layout f))))

  (define all-labels '())
  (define (note-label! l) (set! all-labels (cons l all-labels)) l)

  (define (offset->slot-index off)
    (quotient (- off abi-frame-header-bytes) riscv64-word-bytes))

  (define (emit-fn f)
    (define name (rt-function-name f))
    (define liveness (analyze-rt-function-liveness f))
    (define code-map-rev '())
    (define params (rt-function-params f))
    (define body (rt-function-body f))
    (define layout (hash-ref layouts name))
    (define nparams (fn-layout-nparams layout))
    (define capacity (fn-layout-capacity layout))
    (define frame-size (fn-layout-frame-size layout))
    (define exit-label (string->symbol (format "rt_exit_~a" name)))
    (define (mk-label tag)
      (note-label! (string->symbol (format "rt_~a_~a_~a" tag name (length all-labels)))))
    (define out-rev '())
    (define (emit! . xs) (set! out-rev (cons xs out-rev)))
    (define fb (make-frame-builder nparams capacity))
    (define (alloc-slot! who)
      (define idx (frame-alloc-slot! fb 'raw))
      (frame-slot-offset idx))
    (define (emit-ret-store off)
      (when off (emit! (list 'sd off R-sfp R-t0))))
    (define env (make-hash))
    (define key-env (make-hash))
    (define key-slot (make-hasheq))
    (for ([p (in-vector params)] [i (in-naturals)])
      (hash-set! env (rt-param-name p) (frame-param-offset i))
      (hash-set! key-env (rt-param-name p) p)
      (hash-set! key-slot p i))
    (define (lookup name* form)
      (or (hash-ref env name* #f)
          (error 'rv64-codegen "unbound variable ~a in ~a" name* form)))
    (define (live-slot-indexes node)
      (define keys (liveness-live-after liveness node))
      (sort
       (remove-duplicates
        (for/list ([k (in-list keys)]
                   #:when (hash-has-key? key-slot k))
          (hash-ref key-slot k)))
       <))

    (define (compile-expr e dst)
      (match e
        [(rt-int v)
         (emit! (list 'li R-t0 v)) (emit-ret-store dst)]
        [(rt-bool v)
         (emit! (list 'li R-t0 (if v 1 0))) (emit-ret-store dst)]
        [(rt-void)
         (emit! (list 'li R-t0 0)) (emit-ret-store dst)]
        [(rt-var name* _)
         (define off (lookup name* e))
         (if (and dst (= dst off))
             (void)
             (begin
               (emit! (list 'ld R-t0 R-sfp off))
               (emit-ret-store dst)))]
        [(rt-prim op args)
         (define argc (vector-length args))
         (cond
           [(= argc 1)
            (define s0 (alloc-slot! 'prim))
            (compile-expr (vector-ref args 0) s0)
            (emit! (list 'ld R-t0 R-sfp s0))
            (case op
              [(neg) (emit! (list 'sub R-t0 R-zero R-t0))]
              [(lnot) (emit! (list 'xori R-t0 R-t0 1))]
              [(bnot) (emit! (list 'xori R-t0 R-t0 -1))]
              [else (error 'rv64-codegen "unsupported unary primitive ~a" op)])
            (emit-ret-store dst)]
           [(= argc 2)
            (define s0 (alloc-slot! 'prim))
            (define s1 (alloc-slot! 'prim))
            (compile-expr (vector-ref args 0) s0)
            (compile-expr (vector-ref args 1) s1)
            (emit! (list 'ld R-t0 R-sfp s0))
            (emit! (list 'ld R-t1 R-sfp s1))
            (case op
              [(+) (emit! (list 'add R-t0 R-t0 R-t1))]
              [(-) (emit! (list 'sub R-t0 R-t0 R-t1))]
              [(*) (emit! (list 'mul R-t0 R-t0 R-t1))]
              [(/) (emit! (list 'div R-t0 R-t0 R-t1))]
              [(rem) (emit! (list 'rem R-t0 R-t0 R-t1))]
              [(band land) (emit! (list 'and R-t0 R-t0 R-t1))]
              [(bor lor) (emit! (list 'or R-t0 R-t0 R-t1))]
              [(bxor) (emit! (list 'xor R-t0 R-t0 R-t1))]
              [(=) (emit! (list 'sub R-t0 R-t0 R-t1))
                   (emit! (list 'sltiu R-t0 R-t0 1))]
              [(!=) (emit! (list 'sub R-t0 R-t0 R-t1))
                    (emit! (list 'sltu R-t0 R-zero R-t0))]
              [(<) (emit! (list 'slt R-t0 R-t0 R-t1))]
              [(<=) (emit! (list 'slt R-t2 R-t1 R-t0))
                    (emit! (list 'xori R-t0 R-t2 1))]
              [(>) (emit! (list 'slt R-t0 R-t1 R-t0))]
              [(>=) (emit! (list 'slt R-t2 R-t0 R-t1))
                    (emit! (list 'xori R-t0 R-t2 1))]
              [(shl) (emit! (list 'sll R-t0 R-t0 R-t1))]
              [(shr) (emit! (list 'srl R-t0 R-t0 R-t1))]
              [(sar) (emit! (list 'sra R-t0 R-t0 R-t1))]
              [else (error 'rv64-codegen "unsupported binary primitive ~a" op)])
            (emit-ret-store dst)]
           [else (error 'rv64-codegen "unsupported primitive arity ~a" op)])]
        [(rt-if test then alt)
         (define test-slot (alloc-slot! 'if))
         (compile-expr test test-slot)
         (define else-l (mk-label 'else))
         (define end-l (mk-label 'endif))
         (emit! (list 'ld R-t0 R-sfp test-slot))
         (emit! (branch-form 'beq R-t0 R-zero else-l))
         (compile-expr then dst)
         (emit! (jump-form end-l))
         (emit! (list 'label else-l))
         (compile-expr alt dst)
         (emit! (list 'label end-l))]
        [(rt-begin exprs)
         (define n (vector-length exprs))
         (cond
           [(zero? n) (compile-expr (rt-void) dst)]
           [(= n 1) (compile-expr (vector-ref exprs 0) dst)]
           [else
            (for ([i (in-range (sub1 n))])
              (compile-expr (vector-ref exprs i) #f))
            (compile-expr (vector-ref exprs (sub1 n)) dst)])]
        [(rt-let bindings body)
         (define saved '())
         (for ([b (in-vector bindings)])
           (define nm (rt-let-binding-name b))
           (define slot (alloc-slot! 'let))
           (compile-expr (rt-let-binding-init b) slot)
           (set! saved (cons (list nm (hash-ref env nm #f) (hash-ref key-env nm #f)) saved))
           (hash-set! env nm slot)
           (hash-set! key-env nm b)
           (hash-set! key-slot b (offset->slot-index slot)))
         (define n (vector-length body))
         (for ([i (in-range (sub1 n))])
           (compile-expr (vector-ref body i) #f))
         (compile-expr (vector-ref body (sub1 n)) dst)
         (for ([saved-item (in-list saved)])
           (define nm (car saved-item))
           (define old-slot (cadr saved-item))
           (define old-key (caddr saved-item))
           (if old-slot
               (hash-set! env nm old-slot)
               (hash-remove! env nm))
           (if old-key
               (hash-set! key-env nm old-key)
               (hash-remove! key-env nm)))]
        [(rt-set! nm rhs _)
         (define off (lookup nm e))
         (define tmp (alloc-slot! 'set!))
         (compile-expr rhs tmp)
         (emit! (list 'ld R-t0 R-sfp tmp))
         (emit! (list 'sd off R-sfp R-t0))]
        [(rt-return v)
         (cond
           [(rt-call? v)
            ;; Tail call: reuse the current frame (ABI §8.3), keep SFP[0]/SFP[1],
            ;; copy arguments into target parameter slots in increasing order
            ;; (source slots are always at or above their destination slots),
            ;; and jump directly to the callee entry.
            (define callee (rt-call-callee v))
            (define args (rt-call-args v))
            (define callee-layout (hash-ref layouts callee))
            (define callee-frame-size (fn-layout-frame-size callee-layout))
            (define arg-slots
              (for/list ([a (in-vector args)])
                (define s (alloc-slot! 'tail-call-arg))
                (compile-expr a s)
                s))
            (emit! (list 'li R-t3 callee-frame-size))
            (emit! (list 'add R-t4 R-sfp R-t3))
            (emit! (branch-form 'blt R-slim R-t4
                                (runtime-label 'stack-overflow)))
            (for ([s (in-list arg-slots)] [i (in-naturals)])
              (emit! (list 'ld R-t0 R-sfp s))
              (emit! (list 'sd (slot-offset i) R-sfp R-t0)))
            (emit! (jump-form (entry-label callee)))]
           [else
            (if v
                (let ([tmp (alloc-slot! 'return)])
                  (compile-expr v tmp)
                  (emit! (list 'ld R-rv R-sfp tmp)))
                (emit! (list 'li R-rv 0)))
            (emit! (jump-form exit-label))])]
        [(rt-call callee args _)
         (define callee-layout (hash-ref layouts callee))
         (define callee-frame-size (fn-layout-frame-size callee-layout))
         (define arg-slots
           (for/list ([a (in-vector args)])
             (define s (alloc-slot! 'call-arg))
             (compile-expr a s)
             s))
         (define ret-l (mk-label 'ret))
         (emit! (list 'li R-t3 frame-size))
         (emit! (list 'add R-t2 R-sfp R-t3))
         (emit! (list 'li R-t3 callee-frame-size))
         (emit! (list 'add R-t4 R-t2 R-t3))
         (emit! (branch-form 'blt R-slim R-t4
                             (runtime-label 'stack-overflow)))
         (emit! (list 'la-pcrel R-t0 (label-ref ret-l)))
         (emit! (list 'sd abi-frame-return-offset R-t2 R-t0))
         (emit! (list 'sub R-t1 R-sfp R-seg))
         (emit! (list 'sd abi-frame-parent-offset R-t2 R-t1))
         (for ([s (in-list arg-slots)] [i (in-naturals)])
           (emit! (list 'ld R-t0 R-sfp s))
           (emit! (list 'sd (slot-offset i) R-t2 R-t0)))
         (emit! (list 'addi R-sfp R-t2 0))
         (emit! (jump-form (entry-label callee)))
         (emit! (list 'label ret-l))
         (set! code-map-rev
               (cons (make-code-map-entry ret-l (live-slot-indexes e))
                     code-map-rev))
         (when dst (emit! (list 'sd dst R-sfp R-rv)))]
        [_
         (error 'rv64-codegen "unsupported AST expression ~s" e)]))

    (emit! (list 'label (entry-label name)))
    (for ([x (in-vector body)]) (compile-expr x #f))
    (emit! (list 'li R-rv 0))
    (emit! (jump-form exit-label))
    (emit! (list 'label exit-label))
    (emit! (list 'ld R-t0 R-sfp abi-frame-return-offset))
    (emit! (list 'ld R-t1 R-sfp abi-frame-parent-offset))
    (emit! (list 'add R-sfp R-seg R-t1))
    (emit! (list 'jalr R-zero R-t0 0))
    (define fd (finish-frame-builder fb frame-size))
    (values (append* (reverse out-rev))
            (make-code-desc name (entry-label name) fd 0
                            (reverse code-map-rev))))

  (define boot-label (runtime-label 'boot))
  (define halt-label (runtime-label 'halt))
  ;; TODO(B-03): current overflow path traps to 255; M1 will replace it with
  ;; the segmented-stack overflow helper.
  (define stack-fail-label (runtime-label 'stack-overflow))
  (set! all-labels (list halt-label stack-fail-label boot-label))
  (define fn-emits
    (for/list ([f (in-vector functions)]) (call-with-values (lambda () (emit-fn f)) list)))
  (define body-items
    (append* (for/list ([e (in-list fn-emits)]) (car e))))
  (define code-descs
    (for/list ([e (in-list fn-emits)]) (cadr e)))
  (define rodata-items
    (append* (for/list ([cd (in-list code-descs)]) (code-desc->rich-data cd))))
  (define rodata-labels
    (append* (for/list ([cd (in-list code-descs)]) (code-desc->labels cd))))

  (define stack-addr rv64-boot-stack-address)
  (define stack-limit rv64-boot-stack-limit)
  (define main-name entry-name)
  (define main-f (hash-ref fn-table main-name))
  (when (> (vector-length (rt-function-params main-f)) 0)
    (error 'rv64-codegen "entry function ~a must not take parameters in v0" main-name))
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
      ,(jump-form (entry-label main-name))))

  (define halt-items
    `((label ,halt-label)
      (li ,R-t0 ,rv64-boot-trap-address)
      (li ,R-t1 16)
      (sll ,R-t2 ,R-rv ,R-t1)
      (li ,R-t3 ,rv64-boot-trap-magic)
      (or ,R-t2 ,R-t2 ,R-t3)
      (sw 0 ,R-t0 ,R-t2)
      ,(jump-form halt-label)))

  (define stack-fail-items
    `((label ,stack-fail-label)
      (li ,R-rv 255)
      ,(jump-form halt-label)))

  (define program-items
    (append boot-items body-items halt-items stack-fail-items))
  (define defined-labels
    (for/list ([item (in-list program-items)]
               #:when (and (pair? item) (eq? (car item) 'label)))
      (cadr item)))
  (asm-program program-items rodata-items defined-labels rodata-labels))

(define (compile-rt-program program)
  (rv64-image-bytes (compile-rt-program/asm program)))

