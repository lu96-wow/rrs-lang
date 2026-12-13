#lang racket/base

;; MIR 校验。
;;
;; 这里只校验“数据形状”与不变量，不做 liveness/alloc。
;; select 之后用 #:final? #f；finalize 之后用 #:final? #t 确保没有 vreg。

(provide verify-mir-module
         verify-mir-code
         mir-labels)

(require racket/list
         racket/match
         "../common/api.rkt"
         "../core/api.rkt"
         "mir.rkt")

(define (errorf fmt . args) (apply error 'mir-verify fmt args))

(define (mir-labels c)
  (define out (make-hash))
  (define (note-label! x)
    (when (m-label? x) (hash-set! out (m-label-id x) #t)))
  (for ([b (in-list (mir-code-blocks c))])
    (hash-set! out (mir-block-label b) #t)
    (for ([i (in-list (mir-block-instrs b))])
      (case (mir-instr-op i)
        [(label) (note-label! (car (mir-instr-args i)))]
        [(call) (note-label! (list-ref (mir-instr-args i) 4))]
        [else (void)]))
    (define t (mir-block-term b))
    (when (and t (eq? (mir-instr-op t) 'tailcall))
      (note-label! (list-ref (mir-instr-args t) 2))))
  out)

(define (verify-mir-module m #:final? [final? #f])
  (for ([c (in-list (mir-module-codes m))])
    (verify-mir-code c #:final? final?))
  (void))

(define (verify-mir-code c #:final? [final? #f])
  (define labels (mir-labels c))
  (unless (hash-has-key? labels (mir-code-entry c))
    (errorf "entry block ~a missing in ~a" (mir-code-entry c) (mir-code-label c)))

  (define vregs (make-hash))
  (define keys (make-hash))
  (define (register-vreg! v where)
    (unless (mir-vreg? v)
      (errorf "~a: not a vreg: ~a" where v))
    (check-vreg! v where final?)
    (define old (hash-ref vregs (mir-vreg-id v) #f))
    (when (and old (not (eq? old v)))
      (errorf "~a: duplicate vreg id ~a" where (mir-vreg-id v)))
    (hash-set! vregs (mir-vreg-id v) v)
    (define k (mir-vreg-key v))
    (define old-id (hash-ref keys k #f))
    (when (and old-id (not (= old-id (mir-vreg-id v))))
      (errorf "~a: duplicate vreg key ~a" where k))
    (hash-set! keys k (mir-vreg-id v)))

  (define (check-operand! x where #:vregs? [expect-vregs? #t])
    (cond
      [(m-vreg? x)
       (when final?
         (errorf "~a: final MIR still contains vreg ~a" where (mir-vreg-id (m-vreg-v x))))
       (when expect-vregs?
         (register-vreg! (m-vreg-v x) where))]
      [(m-fresh? x)
       (when final?
         (errorf "~a: final MIR still contains fresh slot ~a" where (m-fresh-id x)))]
      [(mir-operand? x) (void)]
      [(or (not x)
           (pair? x)
           (vector? x)
           (hash? x))
       ;; 某些 op 的 args 是列表/符号/特殊数据；递归检查其中的操作数。
       (cond
         [(pair? x) (for-each (lambda (y) (check-operand! y where #:vregs? expect-vregs?)) x)]
         [(vector? x) (for-each (lambda (y) (check-operand! y where #:vregs? expect-vregs?)) (vector->list x))]
         [(hash? x) (for-each (lambda (y) (check-operand! y where #:vregs? expect-vregs?)) (hash-values x))]
         [else (void)])]
      [else (void)]))

  (define (vreg! x where)
    (unless (m-vreg? x)
      (errorf "~a: expected vreg, got ~a" where x))
    (check-operand! x where))

  (define (preg-or-vreg! x where)
    (unless (or (m-vreg? x) (m-preg? x))
      (errorf "~a: expected reg operand, got ~a" where x))
    (check-operand! x where))

  (define (value! x where)
    (unless (or (m-vreg? x) (m-preg? x) (m-imm? x) (m-code-size? x))
      (errorf "~a: expected value operand, got ~a" where x))
    (check-operand! x where))

  (define (base! x where)
    (unless (or (m-vreg? x) (m-preg? x) (m-frame? x) (m-fresh? x))
      (errorf "~a: expected base operand, got ~a" where x))
    (check-operand! x where))

  (define (imm! x where)
    (unless (m-imm? x)
      (errorf "~a: expected immediate, got ~a" where x))
    (check-operand! x where))

  (define (type! x where)
    (unless (m-type? x)
      (errorf "~a: expected type, got ~a" where x))
    (check-operand! x where))

  (define (label! x where)
    (unless (m-label? x)
      (errorf "~a: expected label, got ~a" where x))
    (unless (hash-has-key? labels (m-label-id x))
      (errorf "~a: unknown label ~a" where (m-label-id x)))
    (check-operand! x where))

  (define (backup! x where)
    (unless (or (m-frame? x) (m-fresh? x))
      (errorf "~a: expected backup frame operand, got ~a" where x))
    (check-operand! x where))

  (define (check-instr! i where)
    (define op (mir-instr-op i))
    (define args (mir-instr-args i))
    (define (arity n)
      (unless (= (length args) n)
        (errorf "~a: ~a expects ~a args, got ~a" where op n (length args))))
    (case op
      [(li)
       (arity 2)
       (preg-or-vreg! (list-ref args 0) where)
       (unless (or (m-imm? (list-ref args 1))
                   (m-sym? (list-ref args 1))
                   (m-label? (list-ref args 1)))
         (errorf "~a: li source must be imm/sym/label" where))]
      [(mov)
       (arity 2)
       (preg-or-vreg! (list-ref args 0) where)
       (preg-or-vreg! (list-ref args 1) where)]
      [(binop cmp)
       (arity 4)
       (preg-or-vreg! (list-ref args 1) where)
       (value! (list-ref args 2) where)
       (value! (list-ref args 3) where)]
      [(norm)
       (arity 3)
       (preg-or-vreg! (list-ref args 0) where)
       (value! (list-ref args 1) where)
       (type! (list-ref args 2) where)]
      [(lea)
       (arity 3)
       (preg-or-vreg! (list-ref args 0) where)
       (value! (list-ref args 1) where)
       (value! (list-ref args 2) where)]
      [(lea-frame)
       (arity 2)
       (preg-or-vreg! (list-ref args 0) where)
       (unless (m-frame? (list-ref args 1))
         (errorf "~a: lea-frame expects frame operand" where))]
      [(load)
       (arity 4)
       (type! (list-ref args 0) where)
       (preg-or-vreg! (list-ref args 1) where)
       (base! (list-ref args 2) where)
       (value! (list-ref args 3) where)]
      [(store)
       (arity 4)
       (type! (list-ref args 0) where)
       (base! (list-ref args 1) where)
       (value! (list-ref args 2) where)
       (value! (list-ref args 3) where)]
      [(copy-bytes)
       (arity 3)
       (preg-or-vreg! (list-ref args 0) where)
       (preg-or-vreg! (list-ref args 1) where)
       (imm! (list-ref args 2) where)]
      [(zero-bytes)
       (arity 2)
       (preg-or-vreg! (list-ref args 0) where)
       (imm! (list-ref args 1) where)]
      [(label)
       (arity 1)
       (unless (m-label? (car args))
         (errorf "~a: label op expects m-label" where))]
      [(jump)
       (arity 1)
       (label! (car args) where)]
      [(brz brnz)
       (arity 2)
       (value! (list-ref args 0) where)
       (label! (list-ref args 1) where)]
      [(ret)
       (arity 2)
       (define v (list-ref args 0))
       (unless (or (not v) (or (m-vreg? v) (m-preg? v) (m-frame? v)))
         (errorf "~a: ret expects vreg/preg/frame or #f" where))
       (when v (check-operand! v where))
       (define rt (list-ref args 1))
       (unless (or (not rt) (m-type? rt))
         (errorf "~a: ret type must be m-type or #f" where))]
      [(call)
       ;; (dst type sym rands ret-id) ; stage-1 macro, later expanded by expand-abi
       (arity 5)
       (define dst (list-ref args 0))
       (unless (or (not dst) (m-vreg? dst) (m-preg? dst) (m-frame? dst))
         (errorf "~a: call dst must be vreg/preg/frame/#f" where))
       (when dst (check-operand! dst where))
       (define dt (list-ref args 1))
       (unless (or (not dt) (m-type? dt))
         (errorf "~a: call dst type must be m-type or #f" where))
       (unless (m-sym? (list-ref args 2))
         (errorf "~a: call sym must be m-sym" where))
       (for-each (lambda (r)
                   (unless (or (m-vreg? r) (m-preg? r) (m-frame? r))
                     (errorf "~a: call rand must be vreg/preg/frame" where))
                   (check-operand! r where))
                 (list-ref args 3))
       (label! (list-ref args 4) where)]
      [(tailcall)
       ;; (sym rands ret-id)
       (arity 3)
       (for-each (lambda (r)
                   (unless (or (m-vreg? r) (m-preg? r) (m-frame? r))
                     (errorf "~a: tailcall rand must be vreg/preg/frame" where))
                   (check-operand! r where))
                 (list-ref args 1))
       (label! (list-ref args 2) where)]
      [(call-jump)
       ;; (target)
       (arity 1)
       (unless (or (m-sym? (car args)) (m-vreg? (car args)) (m-preg? (car args)))
         (errorf "~a: call-jump target must be sym/vreg/preg" where))
       (check-operand! (car args) where)]
      [(tailjump)
       (arity 1)
       (unless (or (m-sym? (car args)) (m-vreg? (car args)) (m-preg? (car args)))
         (errorf "~a: tailjump target must be sym/vreg/preg" where))
       (check-operand! (car args) where)]
      [(save restore)
       (arity 2)
       (define v (list-ref args 0))
       (vreg! v where)
       (backup! (list-ref args 1) where)]
      [(safepoint)
       (arity 0)]
      [(asm)
       ;; (raw-one name->vreg uses defs clobbers)
       (arity 5)
       (for-each (lambda (x) (check-operand! x where)) args)]
      [(asm-start)
       ;; (fixed-defs)
       (arity 1)
       (for-each (lambda (x) (check-operand! x where)) (car args))]
      [(asm-end)
       ;; (end-live)
       (arity 1)
       (for-each (lambda (x) (check-operand! x where)) (car args))]
      [else
       (errorf "~a: unknown MIR op ~a" where op)])
    (check-operand! (mir-instr-args i) where))

  (define (check-term! i where)
    (unless (mir-block-term? i)
      (errorf "~a: bad block term ~a" where i))
    (check-instr! i where))

  (for ([b (in-list (mir-code-blocks c))])
    (define where (format "~a/~a" (mir-code-label c) (mir-block-label b)))
    (for ([i (in-list (mir-block-instrs b))])
      (when (memq (mir-instr-op i) '(jump brz brnz ret tailcall))
        (errorf "~a: jump/ret op in instruction list" where))
      (check-instr! i where))
    (define t (mir-block-term b))
    (when t (check-term! t where)))

  ;; 所有出现在 args 里的 vreg 都已注册。再检查 vreg 自身的引用一致性。
  (for ([v (in-hash-values vregs)])
    (check-vreg! v "vreg" final?))
  (void))

(define (check-vreg! v where final?)
  (define kind (mir-vreg-kind v))
  (define fixed (mir-vreg-fixed v))
  (define backup (mir-vreg-backup v))
  (define spillable? (mir-vreg-spillable? v))
  (case kind
    [(value)
     (unless spillable? (errorf "~a: value vreg ~a must be spillable" where (mir-vreg-id v)))
     (when fixed (errorf "~a: value vreg ~a must not be fixed" where (mir-vreg-id v)))
     (unless (mir-vreg-type v)
       (errorf "~a: value vreg ~a needs a type" where (mir-vreg-id v)))
     (unless (m-frame? backup)
       (errorf "~a: value vreg ~a needs a frame backup" where (mir-vreg-id v)))]
    [(asm)
     (unless spillable? (errorf "~a: asm vreg ~a must be spillable" where (mir-vreg-id v)))
     (when fixed (errorf "~a: asm vreg ~a must not be fixed here" where (mir-vreg-id v)))
     (unless (mir-vreg-type v)
       (errorf "~a: asm vreg ~a needs a type" where (mir-vreg-id v)))
     (unless (or (m-frame? backup) (m-fresh? backup))
       (errorf "~a: asm vreg ~a needs a backup" where (mir-vreg-id v)))]
    [(fixed)
     (unless (symbol? fixed)
       (errorf "~a: fixed vreg ~a needs a preg" where (mir-vreg-id v)))
     (when spillable? (errorf "~a: fixed vreg ~a must not be spillable" where (mir-vreg-id v)))]
    [(scratch)
     (when spillable? (errorf "~a: scratch vreg ~a must not be spillable" where (mir-vreg-id v)))
     (when fixed (errorf "~a: scratch vreg ~a must not be fixed" where (mir-vreg-id v)))
     (when backup (errorf "~a: scratch vreg ~a must not have a backup" where (mir-vreg-id v)))]
    [else (errorf "~a: bad vreg kind ~a" where kind)])
  (unless (eq? (mir-vreg-class v) 'gpr)
    (errorf "~a: unsupported vreg class ~a" where (mir-vreg-class v)))
  (when final?
    (when (m-fresh? backup)
      (errorf "~a: final MIR has fresh backup for vreg ~a" where (mir-vreg-id v))))
  (void))
