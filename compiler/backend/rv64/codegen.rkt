#lang racket/base

;; RV64 backend for the first rt vertical slice.
;;
;; Emits an in-memory RV64 flat image for QEMU virt using the unified ABI in
;; design/abi.md:
;;   - fixed registers: rv=x10, ctx=x22, seg=x23, slim=x24, lim=x25, ap=x26, sfp=x27
;;   - 2-word frame header: SFP[0]=return PC, SFP[1]=parent segment offset
;;   - caller builds callee frame, args live in callee parameter slots
;;   - no machine sp/ra for Scheme/rt calls; calls use jump/return through SFP[0]
;;   - segmented stack header (64B); this first slice checks stack limit and
;;     uses a single preallocated segment, with stack_fail trap on overflow.
;;
;; Direct calls are known at compile time. TCO, closures, GC and full
;; continuation capture are follow-up layers; the AST/ABI contract is kept
;; compatible (jump-based calls, parent offsets, frame slots).

(provide
 compile-rt-program
 compile-rt-program/asm
 rv64-image-bytes)

(require racket/list
         "../../abi/api.rkt"
         "../../lang/rt/frontend.rkt"
         "../../../refs/racket-s-compiler/riscv/riscv-compiler/api.rkt")

;; ---------------------------------------------------------------------------
;; registers (obtained from the ABI single source)

(define (role-register role)
  (riscv64-abi-name (riscv64-fixed-role-register role)))

(define R-sfp (role-register 'sfp))
(define R-seg (role-register 'seg))
(define R-slim (role-register 'slim))
(define R-lim (role-register 'lim))
(define R-ap (role-register 'ap))
(define R-ctx (role-register 'ctx))
(define R-rv (role-register 'rv))
(define R-zero (role-register 'zero))

;; caller-clobbered scratch registers (not fixed ABI roles)
(define R-t0 (riscv64-abi-name 5))
(define R-t1 (riscv64-abi-name 6))
(define R-t2 (riscv64-abi-name 7))
(define R-t3 (riscv64-abi-name 28))
(define R-t4 (riscv64-abi-name 29))
(define R-t5 (riscv64-abi-name 30))
(define R-t6 (riscv64-abi-name 31))

;; ---------------------------------------------------------------------------
;; small helpers

(define (align-up n align)
  (let* ([a (max 1 align)]
         [r (modulo n a)])
    (if (zero? r) n (+ n (- a r)))))

(define frame-header-bytes abi-frame-header-bytes)
(define (slot-offset index) (+ frame-header-bytes (* 8 index)))

(define (label-ref name) (list name))
(define (reg r) r)

;; ---------------------------------------------------------------------------
;; frame layout estimate
;;
;; We use a conservative slot capacity: enough for every expression node,
;; every let binding and a small reserve. Actual slot allocation during code
;; emission is deterministic and checked against this capacity, so the frame
;; size is known before emitting call sites.

(define (expr-nodes e)
  (case (car e)
    [(int bool var void) 1]
    [(prim) (+ 1 (for/sum ([x (in-list (caddr e))]) (expr-nodes x)))]
    [(call) (+ 1 (for/sum ([x (in-list (caddr e))]) (expr-nodes x)))]
    [(if) (+ 1 (expr-nodes (cadr e)) (expr-nodes (caddr e)) (expr-nodes (cadddr e)))]
    [(begin) (+ 1 (for/sum ([x (in-list (cadr e))]) (expr-nodes x)))]
    [(let) (+ 1
             (for/sum ([b (in-list (cadr e))]
                       #:do [(define init (caddr b))]) (expr-nodes init))
             (for/sum ([x (in-list (caddr e))]) (expr-nodes x))
             (length (cadr e)))]
    [(set!) (+ 1 (expr-nodes (caddr e)))]
    [(return) (+ 1 (if (cadr e) (expr-nodes (cadr e)) 0))]
    [else 1]))

(define (body-nodes body)
  (for/sum ([e (in-list body)]) (expr-nodes e)))

(define (let-var-count e)
  (case (car e)
    [(prim call) (for/sum ([x (in-list (caddr e))]) (let-var-count x))]
    [(if) (+ (let-var-count (cadr e)) (let-var-count (caddr e)) (let-var-count (cadddr e)))]
    [(begin) (for/sum ([x (in-list (cadr e))]) (let-var-count x))]
    [(let) (+ (length (cadr e))
              (for/sum ([b (in-list (cadr e))]) (let-var-count (caddr b)))
              (for/sum ([x (in-list (caddr e))]) (let-var-count x)))]
    [(set!) (let-var-count (caddr e))]
    [(return) (if (cadr e) (let-var-count (cadr e)) 0)]
    [else 0]))

(define (body-let-vars body)
  (for/sum ([e (in-list body)]) (let-var-count e)))

(struct fn-layout (nparams capacity frame-size) #:transparent)

(define (function-layout f)
  (define params (rt-function-params f))
  (define body (rt-function-body f))
  (define nparams (length params))
  ;; generous upper bound; cap is not an ABI-visible number
  (define capacity
    (+ nparams (body-let-vars body) (body-nodes body) 8))
  (define frame-size
    (align-up (+ frame-header-bytes (* 8 capacity)) 16))
  (fn-layout nparams capacity frame-size))

(define (entry-label name)
  (string->symbol (format "rt_fn_~a" name)))

;; ---------------------------------------------------------------------------
;; assembly emission

(define (compile-rt-program/asm program)
  (define functions (rt-program-functions program))
  (define entry-name (rt-program-entry program))
  (define fn-table
    (for/hash ([f (in-list functions)])
      (values (rt-function-name f) f)))
  (define layouts
    (for/hash ([f (in-list functions)])
      (values (rt-function-name f) (function-layout f))))

  (define all-labels '())
  (define (note-label! l) (set! all-labels (cons l all-labels)) l)

  (define (emit-fn f)
    (define name (rt-function-name f))
    (define params (rt-function-params f))
    (define ret (rt-function-ret f))
    (define body (rt-function-body f))
    (define layout (hash-ref layouts name))
    (define nparams (fn-layout-nparams layout))
    (define capacity (fn-layout-capacity layout))
    (define frame-size (fn-layout-frame-size layout))
    (define exit-label (string->symbol (format "rt_exit_~a" name)))
    (define (mk-label tag)
      (note-label! (string->symbol (format "rt_~a_~a_~a" tag name (length all-labels)))))
    (define out-rev '())
    (define (emit! . xs)
      (set! out-rev (cons xs out-rev)))
    (define (emit1 x) (emit! x))
    (define next-slot nparams)
    (define (alloc-slot! who)
      (when (>= next-slot capacity)
        (error 'rv64-codegen "slot capacity exhausted in ~a (~a)" name who))
      (begin0 (slot-offset next-slot)
        (set! next-slot (add1 next-slot))))
    (define (emit-ret-store off)
      (when off
        (emit! (list 'sd off R-sfp R-t0))))
    (define env (make-hash))
    (for ([p (in-list params)]
          [i (in-naturals)])
      (hash-set! env (cadr p) (slot-offset i)))
    (define (lookup name* form)
      (or (hash-ref env name* #f)
          (error 'rv64-codegen "unbound variable ~a in ~a" name* name)))

    (define (compile-expr e dst)
      (case (car e)
        [(int)
         (define v (cadr e))
         (emit! (list 'li R-t0 v))
         (emit-ret-store dst)]
        [(bool)
         (emit! (list 'li R-t0 (if (cadr e) 1 0)))
         (emit-ret-store dst)]
        [(void)
         (emit! (list 'li R-t0 0))
         (emit-ret-store dst)]
        [(var)
         (define off (lookup (cadr e) e))
         (if (and dst (= dst off))
             (void)
             (begin
               (emit! (list 'ld R-t0 R-sfp off))
               (emit-ret-store dst)))]
        [(prim)
         (define op (cadr e))
         (define args (caddr e))
         (cond
           [(= (length args) 1)
            (define s0 (alloc-slot! 'prim))
            (compile-expr (car args) s0)
            (emit! (list 'ld R-t0 R-sfp s0))
            (case op
              [(neg) (emit! (list 'sub R-t0 R-zero R-t0))]
              [(lnot) (emit! (list 'xori R-t0 R-t0 1))]
              [(bnot) (emit! (list 'xori R-t0 R-t0 -1))]
              [else (error 'rv64-codegen "unsupported unary primitive ~a" op)])
            (emit-ret-store dst)]
           [(= (length args) 2)
            (define s0 (alloc-slot! 'prim))
            (define s1 (alloc-slot! 'prim))
            (compile-expr (car args) s0)
            (compile-expr (cadr args) s1)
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
        [(if)
         (define test-slot (alloc-slot! 'if))
         (compile-expr (cadr e) test-slot)
         (define else-l (mk-label 'else))
         (define end-l (mk-label 'endif))
         (emit! (list 'ld R-t0 R-sfp test-slot))
         (emit! (list 'beqz (label-ref else-l) R-t0))
         (compile-expr (caddr e) dst)
         (emit! (list 'j (label-ref end-l)))
         (emit! (list 'label else-l))
         (compile-expr (cadddr e) dst)
         (emit! (list 'label end-l))]
        [(begin)
         (define es (cadr e))
         (cond
           [(null? es) (compile-expr (list 'void) dst)]
           [(null? (cdr es)) (compile-expr (car es) dst)]
           [else
            (for ([x (in-list (drop-right es 1))])
              (compile-expr x #f))
            (compile-expr (last es) dst)])]
        [(let)
         (define bindings (cadr e))
         (define body (caddr e))
         ;; `let` bindings are sequential (let*-like) in the rt AST.  Save the
         ;; previous mapping for each shadowed name so the outer lexical
         ;; environment is restored after the body, even when this let appears
         ;; in a non-tail expression position.
         (define saved '())
         (for ([b (in-list bindings)])
           (define nm (car b))
           (define init (caddr b))
           (define slot (alloc-slot! 'let))
           (compile-expr init slot)
           (set! saved (cons (cons nm (hash-ref env nm #f)) saved))
           (hash-set! env nm slot))
         (for ([x (in-list (drop-right body 1))])
           (compile-expr x #f))
         (compile-expr (last body) dst)
         (for ([pr (in-list saved)])
           (if (cdr pr)
               (hash-set! env (car pr) (cdr pr))
               (hash-remove! env (car pr))))]
        [(set!)
         (define nm (cadr e))
         (define rhs (caddr e))
         (define off (lookup nm e))
         (define tmp (alloc-slot! 'set!))
         (compile-expr rhs tmp)
         (emit! (list 'ld R-t0 R-sfp tmp))
         (emit! (list 'sd off R-sfp R-t0))]
        [(return)
         (cond
           [(cadr e)
            (define tmp (alloc-slot! 'return))
            (compile-expr (cadr e) tmp)
            (emit! (list 'ld R-rv R-sfp tmp))]
           [else
            (emit! (list 'li R-rv 0))])
         (emit! (list 'j (label-ref exit-label)))]
        [(call)
         (define callee (cadr e))
         (define args (caddr e))
         (define callee-layout (hash-ref layouts callee))
         (define callee-frame-size (fn-layout-frame-size callee-layout))
         (define arg-slots
           (for/list ([a (in-list args)])
             (define s (alloc-slot! 'call-arg))
             (compile-expr a s)
             s))
         (define ret-l (mk-label 'ret))
         (define caller-frame-size frame-size)
         ;; new = sfp + caller-frame-size
         (emit! (list 'li R-t3 caller-frame-size))
         (emit! (list 'add R-t2 R-sfp R-t3))
         ;; check new + callee-frame-size <= slim
         (emit! (list 'li R-t3 callee-frame-size))
         (emit! (list 'add R-t4 R-t2 R-t3))
         (emit! (list 'blt (label-ref 'stack_fail) R-slim R-t4))
         ;; new[0] = return label; new[1] = sfp - seg
         (emit! (list 'la-pcrel R-t0 (label-ref ret-l)))
         (emit! (list 'sd abi-frame-return-offset R-t2 R-t0))
         (emit! (list 'sub R-t1 R-sfp R-seg))
         (emit! (list 'sd abi-frame-parent-offset R-t2 R-t1))
         ;; copy args into callee parameter slots
         (for ([s (in-list arg-slots)]
               [i (in-naturals)])
           (emit! (list 'ld R-t0 R-sfp s))
           (emit! (list 'sd (slot-offset i) R-t2 R-t0)))
         (emit! (list 'addi R-sfp R-t2 0))
         (emit! (list 'jal R-zero (label-ref (entry-label callee))))
         (emit! (list 'label ret-l))
         (if dst
             (emit! (list 'sd dst R-sfp R-rv))
             (void))]
        [else
         (error 'rv64-codegen "unsupported AST expression ~s" e)]))

    ;; emit function body
    (emit! (list 'label (entry-label name)))
    (for ([x (in-list body)])
      (compile-expr x #f))
    ;; default fallthrough return 0; explicit (return ...) jumps to exit-label
    (emit! (list 'li R-rv 0))
    (emit! (list 'label exit-label))
    (emit! (list 'ld R-t0 R-sfp abi-frame-return-offset))
    (emit! (list 'ld R-t1 R-sfp abi-frame-parent-offset))
    (emit! (list 'add R-sfp R-seg R-t1))
    (emit! (list 'jalr R-zero R-t0 0))
    (append* (reverse out-rev)))

  ;; program layout: boot, functions, halt, stack_fail
  (define boot-label 'boot)
  (define halt-label 'halt)
  (define stack-fail-label 'stack_fail)
  (set! all-labels (list halt-label stack-fail-label boot-label))
  (define body-items
    (append*
     (for/list ([f (in-list functions)])
       (emit-fn f))))

  ;; boot code sets up segment header + fake/main frames; stack at fixed RAM
  (define stack-addr #x80100000)
  (define stack-limit #x10000)
  (define main-name entry-name)
  (define main-f (hash-ref fn-table main-name))
  (when (pair? (rt-function-params main-f))
    (error 'rv64-codegen "entry function ~a must not take parameters in v0" main-name))
  (define boot-items
    `((label ,boot-label)
      (li ,R-t0 ,stack-addr)
      ;; segment header (64B)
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
      ;; fake parent frame at seg+64: [halt, parent=0]
      (la-pcrel ,R-t2 ,(label-ref halt-label))
      (sd 64 ,R-t0 ,R-t2)
      (sd 72 ,R-t0 ,R-zero)
      ;; main frame at seg+80: [halt, parent=64]
      (sd 80 ,R-t0 ,R-t2)
      (li ,R-t1 64)
      (sd 88 ,R-t0 ,R-t1)
      ;; fixed ABI registers
      (addi ,R-seg ,R-t0 0)
      (li ,R-t1 ,stack-limit)
      (add ,R-slim ,R-seg ,R-t1)
      (addi ,R-sfp ,R-t0 80)
      (li ,R-ctx 0)
      (jal ,R-zero ,(label-ref (entry-label main-name)))))

  ;; halt: write finisher code = rv (x10) low 16 bits; exit code matches rv
  (define halt-items
    `((label ,halt-label)
      (li ,R-t0 #x100000)
      (li ,R-t1 16)
      (sll ,R-t2 ,R-rv ,R-t1)
      (li ,R-t3 #x5555)
      (or ,R-t2 ,R-t2 ,R-t3)
      (sw 0 ,R-t0 ,R-t2)
      (jal ,R-zero ,(label-ref halt-label))))

  (define stack-fail-items
    `((label ,stack-fail-label)
      (li ,R-rv 255)
      (jal ,R-zero ,(label-ref halt-label))))

  (define program-items
    (append boot-items body-items halt-items stack-fail-items))

  ;; labels in definition order for layout placement
  (define defined-labels
    (for/list ([item (in-list program-items)]
               #:when (and (pair? item) (eq? (car item) 'label)))
      (cadr item)))

  (list (cons 'program-items program-items)
        (cons 'rich-data '())
        (cons 'defined-labels defined-labels)))

(define (compile-rt-program program)
  (define asm (compile-rt-program/asm program))
  (rv64-image-bytes asm))

;; ---------------------------------------------------------------------------
;; image assembly via riscv-compiler

(define rv64-target target-rv64-base)

(define (rv64-image-bytes asm)
  (define program-items (cdr (assoc 'program-items asm)))
  (define rich-data (cdr (assoc 'rich-data asm)))
  (define labels (cdr (assoc 'defined-labels asm)))
  (define code-start #x80000000)
  (define code-end #x80100000)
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
