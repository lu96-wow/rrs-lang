#lang racket/base

;; Instruction operand schema.
;;
;; One table drives liveness, verification, and materialization.  An
;; instruction is:
;;
;;   (op src arg ...)
;;
;; `arg` positions below are 0-based indices into `(arg ...)`, excluding the
;; leading `src`.  For ops with a mnemonic, position 0 is the mnemonic and the
;; value operands start at 1.
;;
;; Roles:
;;   dst       destination that must end in a register
;;   dst-mem   destination that may be written directly to memory
;;   value     ordinary read operand; register or immediate
;;   mem-value read operand that may stay in a slot
;;   addr      address operand; register or frame slot
;;   const / imm / code / global / label / type / op / cc
;;             non-vreg operand positions

(provide op-schema
         op-schema-ref
         instr-role
         instr-reads
         instr-writes
         instr-reads-bits
         instr-writes-bits
         instr-literal-pregs
         instr-args-length
         instr-arg
         instr-operand-vreg-ids
         role-writes?
         role-reads?
         op-pure?)

(require racket/list
         "bitset.rkt"
         "ir.rkt")

(define op-schema
  '((const      (0 dst-mem) (1 const))
    (mov        (0 dst-mem) (1 value))
    (binop      (0 op) (1 dst) (2 value) (3 value))
    (cmp        (0 cc) (1 dst) (2 value) (3 value))
    (norm       (0 dst) (1 value) (2 type))
    (lea        (0 dst) (1 addr) (2 value))
    (load       (0 type) (1 dst) (2 addr) (3 imm))
    (store      (0 type) (1 addr) (2 imm) (3 mem-value))
    (copy-bytes (0 addr) (1 addr) (2 imm))
    (zero-bytes (0 addr) (1 imm))
    (global-get (0 dst) (1 global))
    (global-set (0 global) (1 mem-value))
    (brz        (0 value) (1 label) (2 label))
    (brnz       (0 value) (1 label) (2 label))
    (ret        (0 mem-value))
    (safepoint  (0 label))
    (alloc      (0 dst-mem) (1 imm) (2 imm) (3 imm) (4 state))
    (state-get  (0 op) (1 dst))
    (jump       (0 label))))

(define (op-schema-ref op)
  (assq op op-schema))

(define (instr-args-length instr)
  (length (core-instr-args instr)))

(define (instr-arg instr pos)
  (list-ref (core-instr-args instr) pos))

(define (instr-role op pos nargs)
  (case op
    [(call)
     (cond
       [(= pos 0) 'dst-mem]
       [(= pos 1) 'code]
       [(= pos (sub1 nargs)) 'label]
       [else 'mem-value])]
    [(app)
     ;; Dynamic scheme closure call: (app dst rator arg ... ret-label).
     (cond
       [(= pos 0) 'dst-mem]
       [(= pos (sub1 nargs)) 'label]
       [else 'mem-value])]
    [(app-list)
     ;; Dynamic scheme closure call with argument list:
     ;; (app-list dst rator args-list ret-label).
     (cond
       [(= pos 0) 'dst-mem]
       [(= pos (sub1 nargs)) 'label]
       [else 'mem-value])]
    [(tailcall)
     (if (= pos 0) 'code 'mem-value)]
    [(tailcall-app)
     ;; Dynamic scheme closure tailcall: (tailcall-app rator arg ... label).
     (if (= pos (sub1 nargs)) 'label 'mem-value)]
    [(tailcall-app-list)
     ;; Dynamic scheme closure tailcall with args list:
     ;; (tailcall-app-list rator args-list label).
     (if (= pos (sub1 nargs)) 'label 'mem-value)]
    [(call-ptr)
     (cond
       [(= pos 0) 'dst-mem]
       [(= pos 1) 'target]
       [(= pos 2) 'sig]
       [(= pos (sub1 nargs)) 'label]
       [else 'mem-value])]
    [(tailcall-ptr)
     (cond
       [(= pos 0) 'target]
       [(= pos 1) 'sig]
       [else 'mem-value])]
    [(boundary-call)
     ;; Compiler-managed scheme -> rt call:
     ;; (boundary-call dst code sig flags state arg ... ret-label).
     (cond
       [(= pos 0) 'dst-mem]
       [(= pos 1) 'code]
       [(= pos 2) 'sig]
       [(= pos 3) 'flags]
       [(= pos 4) 'state]
       [(= pos (sub1 nargs)) 'label]
       [else 'mem-value])]
    [(snapshot-capture)
     ;; (snapshot-capture dst off top-end resume-code): allocate bounded stack
     ;; snapshot into snapshot arena and copy active [off, top-end) slice.
     (if (= pos 0) 'dst-mem 'mem-value)]
    [(resume-point)
     ;; (resume-point dst-slot): entry of a continuation resume block; stores
     ;; machine rv into dst-slot.  The block label is also the resume point.
     'mem-value]
    [(resume-continuation)
     ;; (resume-continuation k value): restore snapshot and jump resume-addr.
     'mem-value]
    [(abort-to-prompt)
     ;; (abort-to-prompt prompt value): truncate to prompt boundary and enter
     ;; prompt's abort resume label with value in rv.
     'mem-value]
    [(asm)
     ;; Asm operand roles are carried by the asm fields (reads/writes/fixed),
     ;; not by the generic schema; expose value roles for shape diagnostics.
     'value]
    [else
     (define entry (op-schema-ref op))
     (and entry
          (let ([pair (assv pos (cdr entry))])
            (and pair (cadr pair))))]))


;; Pure value-producing ops: no memory side effects, no control transfer, and
;; safe to drop when their single vreg result is dead.
(define (op-pure? op)
  (and (memq op '(const mov binop cmp norm lea)) #t))

(define (role-reads? role)
  (memq role '(value target mem-value addr)))

(define (role-writes? role)
  (memq role '(dst dst-mem)))

(define (operand-vreg-id x)
  (and (pair? x) (eq? (car x) 'v) (cadr x)))

(define (instr-operand-vreg-ids instr)
  (filter exact-nonnegative-integer?
          (for/list ([a (in-list (core-instr-args instr))])
            (operand-vreg-id a))))

(define (instr-reads instr)
  (define op (core-instr-op instr))
  (cond
    [(eq? op 'asm) (core-asm-reads instr)]
    [else
     (define args (core-instr-args instr))
     (define n (length args))
     (append*
      (for/list ([a (in-list args)] [pos (in-naturals)])
        (define role (instr-role op pos n))
        (if (and (role-reads? role) (operand-vreg-id a))
            (list (operand-vreg-id a))
            '())))]))

(define (instr-writes instr)
  (define op (core-instr-op instr))
  (cond
    [(eq? op 'asm) (core-asm-writes instr)]
    [else
     (define args (core-instr-args instr))
     (define n (length args))
     (append*
      (for/list ([a (in-list args)] [pos (in-naturals)])
        (define role (instr-role op pos n))
        (if (and (role-writes? role) (operand-vreg-id a))
            (list (operand-vreg-id a))
            '())))]))

(define (instr-reads-bits n instr)
  (ids->bits n (instr-reads instr)))

(define (instr-writes-bits n instr)
  (ids->bits n (instr-writes instr)))

;; Physical registers literally present in operands.  Used by materialize to
;; avoid choosing one of them as a spill scratch.
(define (datum-pregs x)
  (cond
    [(and (pair? x) (eq? (car x) 'p) (pair? (cdr x))) (list (cadr x))]
    [(pair? x) (append* (map datum-pregs x))]
    [(vector? x) (append* (for/list ([y (in-vector x)]) (datum-pregs y)))]
    [else '()]))

(define (instr-literal-pregs instr)
  (cond
    [(eq? (core-instr-op instr) 'asm)
     (append (map cadr (core-asm-fixed instr))
             (datum-pregs (core-asm-instrs instr)))]
    [else (datum-pregs (core-instr-args instr))]))
