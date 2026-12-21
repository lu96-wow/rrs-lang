#lang racket/base

;; Profile-driven instruction schema.
;;
;; The schema itself is data in `backend-profile`; this module only implements
;; generic lookups and vreg read/write extraction.  Roles carry the liveness
;; meaning for both vreg liveness and (for profiles with GC metadata) slot
;; liveness.

(provide instr-args-length
         instr-arg
         instr-role
         op-pure?
         role-spec-for
         role-reads?
         role-writes?
         role-reads-slot?
         role-writes-slot?
         instr-operand-vreg-ids
         instr-reads
         instr-writes
         instr-reads-bits
         instr-writes-bits
         instr-literal-pregs
         known-op?)

(require racket/list
         "ir.rkt"
         "bitset.rkt"
         "profile.rkt")

(define (known-op? profile op)
  (or (profile-known-op? profile op)
      (eq? op 'asm)))

(define (instr-args-length instr)
  (length (core-instr-args instr)))

(define (instr-arg instr pos)
  (list-ref (core-instr-args instr) pos))

(define (instr-role profile op pos nargs)
  (cond
    [(eq? op 'asm) 'value]
    [(eq? op 'trap) 'meta-meta] ; no operands; harmless placeholder
    [else
     (define spec (profile-op profile op))
     (cond
       [(not spec) #f]
       [(op-spec-roles spec) ((op-spec-roles spec) pos nargs)]
       [else
        (define role (op-spec-schema->positions spec pos))
        (unless role
          (raise-arguments-error 'schema "no role for operand position"
                                 "op" op "pos" pos))
        role])]))

(define (role-spec-for profile role-name)
  (profile-role profile role-name))

(define (role-reads? profile role-name)
  (and role-name (role-spec-vreg-read? (profile-role profile role-name))))

(define (role-writes? profile role-name)
  (and role-name (role-spec-vreg-write? (profile-role profile role-name))))

(define (role-reads-slot? profile role-name)
  (and role-name (role-spec-slot-read? (profile-role profile role-name))))

(define (role-writes-slot? profile role-name)
  (and role-name (role-spec-slot-write? (profile-role profile role-name))))

(define (op-pure? profile op)
  (define spec (profile-op profile op))
  (and spec (op-spec-pure? spec)))

(define (operand-vreg-id x)
  (and (pair? x) (eq? (car x) 'v) (cadr x)))

(define (instr-operand-vreg-ids instr)
  (filter exact-nonnegative-integer?
          (for/list ([a (in-list (core-instr-args instr))])
            (operand-vreg-id a))))

(define (instr-reads profile instr)
  (define op (core-instr-op instr))
  (cond
    [(eq? op 'asm) (core-asm-reads instr)]
    [else
     (define args (core-instr-args instr))
     (define n (length args))
     (append*
      (for/list ([a (in-list args)] [pos (in-naturals)])
        (define role (instr-role profile op pos n))
        (if (and (role-reads? profile role) (operand-vreg-id a))
            (list (operand-vreg-id a))
            '())))]))

(define (instr-writes profile instr)
  (define op (core-instr-op instr))
  (cond
    [(eq? op 'asm) (core-asm-writes instr)]
    [else
     (define args (core-instr-args instr))
     (define n (length args))
     (append*
      (for/list ([a (in-list args)] [pos (in-naturals)])
        (define role (instr-role profile op pos n))
        (if (and (role-writes? profile role) (operand-vreg-id a))
            (list (operand-vreg-id a))
            '())))]))

(define (instr-reads-bits profile n instr)
  (ids->bits n (instr-reads profile instr)))

(define (instr-writes-bits profile n instr)
  (ids->bits n (instr-writes profile instr)))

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
