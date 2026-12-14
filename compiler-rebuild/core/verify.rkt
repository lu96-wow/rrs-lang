#lang racket/base

;; Core/final IR verification.
;;
;; Passes return diagnostics as data.  The driver is the only place that turns
;; a non-empty list into an exception.

(provide verify-core
         verify-final
         verify-core!
         known-op?)

(require racket/list
         "../common/diagnostic.rkt"
         "ir.rkt"
         "schema.rkt"
         "types.rkt")

(define (diag msg form)
  (make-diagnostic 'core-verify msg form))

(define (known-op? op)
  (or (eq? op 'call) (eq? op 'asm) (and (assq op op-schema) #t)))

;; ---------------------------------------------------------------------------
;; shape checks

(define (check-vreg-id n x who ds)
  (cond
    [(not (core-operand-vreg? x)) ds]
    [(not (exact-nonnegative-integer? (core-operand-vreg-id x)))
     (cons (diag (format "~a: malformed vreg operand" who) x) ds)]
    [(>= (core-operand-vreg-id x) n)
     (cons (diag (format "~a: vreg id out of range" who) x) ds)]
    [else ds]))

(define (check-slot-id nslots x who ds)
  (cond
    [(not (core-operand-slot? x)) ds]
    [(not (exact-nonnegative-integer? (core-operand-slot-id x)))
     (cons (diag (format "~a: malformed slot operand" who) x) ds)]
    [(>= (core-operand-slot-id x) nslots)
     (cons (diag (format "~a: slot id out of range" who) x) ds)]
    [else ds]))

(define (operand-shape-ok? role arg final?)
  (case role
    [(dst) (or (core-operand-vreg? arg)
               (and final? (core-operand-preg? arg)))]
    [(dst-mem) (or (core-operand-vreg? arg)
                   (core-operand-slot? arg)
                   (and final? (core-operand-preg? arg))
                   (not arg))]
    [(value) (or (core-operand-vreg? arg)
                 (core-operand-imm? arg)
                 (core-operand-global? arg)
                 (core-operand-code? arg)
                 (and final? (core-operand-preg? arg)))]
    [(mem-value) (or (core-operand-vreg? arg)
                     (core-operand-slot? arg)
                     (core-operand-imm? arg)
                     (core-operand-global? arg)
                     (core-operand-code? arg)
                     (and final? (core-operand-preg? arg))
                     (not arg))]
    [(addr) (or (core-operand-vreg? arg)
                (core-operand-slot? arg)
                (and final? (core-operand-preg? arg)))]
    [(const) (or (core-operand-imm? arg)
                 (core-operand-global? arg)
                 (core-operand-code? arg))]
    [(imm) (core-operand-imm? arg)]
    [(code) (core-operand-code? arg)]
    [(global) (core-operand-global? arg)]
    [(label) (core-label? arg)]
    [(type) (type? arg)]
    [(op cc) (symbol? arg)]
    [(asm) #t]
    [else #t]))

(define (check-instr-shape instr n nslots labels final?)
  (define op (core-instr-op instr))
  (define args (core-instr-args instr))
  (define nargs (length args))
  (define ds '())
  (unless (known-op? op)
    (set! ds (cons (diag (format "unknown op ~a" op) instr) ds)))
  (cond
    [(eq? op 'call)
     (when (< nargs 3)
       (set! ds (cons (diag "call needs dst, code, and ret label" instr) ds)))]
    [(eq? op 'asm) (void)]
    [else
     (define entry (op-schema-ref op))
     (when entry
       (define max-pos
         (for/fold ([m -1]) ([p (in-list (cdr entry))])
           (max m (car p))))
       (unless (= nargs (add1 max-pos))
         (set! ds (cons (diag (format "~a expects ~a operands, got ~a"
                                      op (add1 max-pos) nargs)
                              instr)
                        ds))))])
  (when (known-op? op)
    (for ([arg (in-list args)] [pos (in-naturals)])
      (define role (instr-role op pos nargs))
      (unless (operand-shape-ok? role arg final?)
        (set! ds (cons (diag (format "~a: operand ~a has wrong shape for role ~a"
                                     op pos role)
                             arg)
                       ds)))
      (set! ds (check-vreg-id n arg (format "~a" op) ds))
      (set! ds (check-slot-id nslots arg (format "~a" op) ds))))
  ds)

(define (vreg-id-list-dense? ids)
  (equal? ids (range (length ids))))

(define (verify-fun-vregs fun)
  (define ds '())
  (define vregs (core-fun-vregs fun))
  (define ids (map core-vreg-id vregs))
  (unless (vreg-id-list-dense? ids)
    (set! ds (cons (diag "vreg ids are not dense 0..n-1" ids) ds)))
  (for ([v (in-list vregs)])
    (unless (core-vreg? v)
      (set! ds (cons (diag "malformed vreg entry" v) ds))))
  ds)

(define (verify-fun-slots fun)
  (define ds '())
  (define slots (core-fun-slots fun))
  (define ids (map core-slot-id slots))
  (unless (vreg-id-list-dense? ids)
    (set! ds (cons (diag "slot ids are not dense 0..n-1" ids) ds)))
  (for ([p (in-list (core-fun-params fun))])
    (unless (and (core-param? p)
                 (exact-nonnegative-integer? (core-param-slot p))
                 (< (core-param-slot p) (length slots)))
      (set! ds (cons (diag "parameter slot does not exist" p) ds))))
  ds)

(define (verify-fun-blocks fun)
  (define ds '())
  (define blocks (core-fun-blocks fun))
  (define labels (map core-block-label blocks))
  (unless (pair? blocks)
    (set! ds (cons (diag "function has no blocks" (core-fun-label fun)) ds)))
  (unless (member (core-fun-entry fun) labels)
    (set! ds (cons (diag "entry label does not exist" (core-fun-entry fun)) ds)))
  (unless (= (length labels) (length (remove-duplicates labels)))
    (set! ds (cons (diag "duplicate block labels" labels) ds)))
  (for ([b (in-list blocks)])
    (unless (core-block? b)
      (set! ds (cons (diag "malformed block" b) ds)))
    (unless (core-term? (core-block-term b))
      (set! ds (cons (diag "block terminator is missing or not a terminator"
                           (core-block-label b))
                     ds)))
    (for ([i (in-list (core-block-instrs b))])
      (when (core-term? i)
        (set! ds (cons (diag "terminator appears in instrs list"
                             (core-block-label b))
                       ds))))
    ;; branch targets
    (define t (core-block-term b))
    (when (core-term? t)
      (for ([target (in-list
                     (case (core-instr-op t)
                       [(jump) (list (list-ref (core-instr-args t) 0))]
                       [(brz brnz) (list (list-ref (core-instr-args t) 1)
                                         (list-ref (core-instr-args t) 2))]
                       [else '()]))])
        (unless (member target labels)
          (set! ds (cons (diag "branch target does not exist" target) ds))))))
  ds)

(define (verify-defs fun)
  (define ds '())
  (define n (core-fun-nvregs fun))
  (define defs (make-vector n #f))
  (for ([instr (in-list (core-fun-instrs fun))])
    (for ([v (in-list (instr-writes instr))])
      (when (< v n) (vector-set! defs v #t))))
  (for ([v (in-range n)])
    (unless (vector-ref defs v)
      (set! ds (cons (diag "vreg has no definition" v) ds))))
  ds)

(define (verify-fun fun final?)
  (define n (core-fun-nvregs fun))
  (define nslots (core-fun-nslots fun))
  (define labels (map core-block-label (core-fun-blocks fun)))
  (append
   (if final? '() (verify-fun-vregs fun))
   (verify-fun-slots fun)
   (verify-fun-blocks fun)
   (if final? '() (verify-defs fun))
   (append*
    (for/list ([instr (in-list (core-fun-instrs fun))])
      (check-instr-shape instr n nslots labels final?)))))

;; ---------------------------------------------------------------------------
;; entry points

(define (verify-core m)
  (cond
    [(not (core-module? m))
     (list (diag "not a core module" m))]
    [else
     (define globals (core-module-globals m))
     (define funs (core-module-funs m))
     (define global-labels (map core-global-label globals))
     (define fun-labels (map core-fun-label funs))
     (append
      (if (= (length global-labels) (length (remove-duplicates global-labels)))
          '()
          (list (diag "duplicate global labels" global-labels)))
      (if (= (length fun-labels) (length (remove-duplicates fun-labels)))
          '()
          (list (diag "duplicate function labels" fun-labels)))
      (append*
       (for/list ([g (in-list globals)])
         (if (and (core-global? g) (type? (core-global-type g)))
             '()
             (list (diag "malformed global" g)))))
      (append*
       (for/list ([f (in-list funs)])
         (if (core-fun? f)
             (verify-fun f #f)
             (list (diag "malformed function" f))))))]))

(define (verify-final fun)
  (define ds (verify-fun fun #t))
  (cond
    [(not (null? (core-fun-vregs fun)))
     (cons (diag "final function still has vreg metadata"
                 (core-fun-vregs fun))
           ds)]
    [else ds]))

(define (verify-core! m)
  (define ds (verify-core m))
  (when (pair? ds)
    (raise-arguments-error 'verify-core
                           "core module has diagnostics"
                           "diagnostics" (map diagnostic->datum ds))))
