#lang racket/base

;; Core/final IR verification.
;;
;; Passes return diagnostics as data.  The driver is the only place that turns
;; a non-empty list into an exception.

(provide verify-core
         verify-final
         verify-core!
         known-op?)

(require (for-syntax racket/base "../common/compiler-site.rkt")
         racket/list
         "../common/diagnostic.rkt"
         "../common/compiler-site.rkt"
         "ir.rkt"
         "schema.rkt"
         "asm-analysis.rkt"
         "types.rkt")

(define (form-loc form)
  (cond
    [(core-instr? form) (src->srcloc (core-instr-src form))]
    [(core-block? form) (src->srcloc (core-block-src form))]
    [(core-fun? form) (src->srcloc (core-fun-src form))]
    [else (src->srcloc form)]))

(define (diag* msg form site)
  (make-diagnostic* 'core-verify msg form (form-loc form) #f site))

(define-syntax (diag stx)
  (syntax-case stx ()
    [(_ msg form)
     #`(diag* msg form (quote #,(syntax->compiler-site stx)))]))

(define (known-op? op)
  (or (memq op '(call tailcall)) (eq? op 'asm) (and (assq op op-schema) #t)))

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

;; ---------------------------------------------------------------------------
;; asm shape

(define (asm-field-present? instr key)
  (and (assq key (cddr instr)) #t))

(define valid-asm-modes '(in out inout temp))

(define (check-asm-instrs instr final?)
  (define ds '())
  (for ([pair (in-list (core-asm-instrs instr))])
    (cond
      [(not (and (list? pair)
                 (= 2 (length pair))
                 (list? (car pair))
                 (pair? (car pair))
                 (symbol? (caar pair))))
       (set! ds (cons (diag "asm instruction must be (datum src)" pair) ds))]
      [(asm-datum-has-vreg? (car pair))
       (set! ds (cons (diag "asm raw instruction contains a vreg operand"
                            (car pair))
                      ds))]
      [else (void)]))
  ds)

(define (check-asm-bind instr n)
  (define ds '())
  (for ([b (in-list (core-asm-bind instr))])
    (unless (and (list? b)
                 (= 3 (length b))
                 (symbol? (car b))
                 (exact-nonnegative-integer? (cadr b))
                 (< (cadr b) n)
                 (memq (caddr b) valid-asm-modes))
      (set! ds (cons (diag "malformed asm bind entry" b) ds))))
  ds)

(define (check-asm-fixed instr n)
  (define ds '())
  (for ([f (in-list (core-asm-fixed instr))])
    (unless (and (list? f)
                 (= 2 (length f))
                 (exact-nonnegative-integer? (car f))
                 (< (car f) n)
                 (symbol? (cadr f)))
      (set! ds (cons (diag "malformed asm fixed-reg entry" f) ds))))
  ds)

(define (check-asm-id-list who ids n ds)
  (for/fold ([ds ds]) ([id (in-list ids)])
    (if (and (exact-nonnegative-integer? id) (< id n))
        ds
        (cons (diag (format "~a: vreg id out of range" who) id) ds))))

(define (check-asm-shape instr n final?)
  (define ds '())
  (cond
    [final?
     (for ([key (in-list '(bind fixed reads writes))])
       (when (asm-field-present? instr key)
         (set! ds (cons (diag (format "final asm still has ~a" key) instr) ds))))
     (unless (asm-field-present? instr 'effects)
       (set! ds (cons (diag "final asm has no effects field" instr) ds)))
     (unless (asm-field-present? instr 'instrs)
       (set! ds (cons (diag "final asm has no instrs field" instr) ds)))
     (set! ds (append (check-asm-instrs instr #t) ds))]
    [else
     (for ([key (in-list '(bind fixed effects reads writes instrs))])
       (unless (asm-field-present? instr key)
         (set! ds (cons (diag (format "asm has no ~a field" key) instr) ds))))
     (set! ds (append (check-asm-bind instr n) ds))
     (set! ds (append (check-asm-fixed instr n) ds))
     (set! ds (check-asm-id-list 'asm-reads (core-asm-reads instr) n ds))
     (set! ds (check-asm-id-list 'asm-writes (core-asm-writes instr) n ds))
     (for ([e (in-list (core-asm-effects instr))])
       (unless (symbol? e)
         (set! ds (cons (diag "asm effect must be a symbol" e) ds))))
     (set! ds (append (check-asm-instrs instr #f) ds))
     ;; Recompute reads/writes from the raw instructions and compare.
     (with-handlers ([exn:fail?
                      (lambda (e)
                        (set! ds (cons (diag "asm analysis failed"
                                            (exn-message e))
                                       ds)))])
       (define bind (core-asm-bind instr))
       (define fixed (core-asm-fixed instr))
       (define name->id (asm-bind-name->id bind))
       (define name->mode (asm-bind-name->mode bind))
       (define fixed-names
         (filter values (asm-fixed-id->name fixed bind)))
       (define-values (reads writes diags)
         (asm-check name->id fixed-names name->mode
                    (core-asm-effects instr) (core-asm-instrs instr)
                    #:srcloc (src->srcloc (core-instr-src instr))))
       (set! ds (append diags ds))
       (unless (equal? reads (core-asm-reads instr))
         (set! ds (cons (diag "asm reads do not match raw instructions"
                              (list 'expected reads 'got (core-asm-reads instr)))
                        ds)))
       (unless (equal? writes (core-asm-writes instr))
         (set! ds (cons (diag "asm writes do not match raw instructions"
                              (list 'expected writes 'got (core-asm-writes instr)))
                        ds))))])
  (reverse ds))

(define (check-instr-shape instr n nslots labels final?)
  (define op (core-instr-op instr))
  (cond
    [(eq? op 'asm) (check-asm-shape instr n final?)]
    [else
     (define args (core-instr-args instr))
     (define nargs (length args))
     (define ds '())
     (unless (known-op? op)
       (set! ds (cons (diag (format "unknown op ~a" op) instr) ds)))
     (cond
       [(eq? op 'call)
        (when (< nargs 3)
          (set! ds (cons (diag "call needs dst, code, and ret label" instr) ds)))]
       [(eq? op 'tailcall)
        (when (< nargs 1)
          (set! ds (cons (diag "tailcall needs a code operand" instr) ds)))]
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
     ds]))

(define (vreg-id-list-dense? ids)
  (equal? ids (range (length ids))))

(define (verify-fun-vregs fun)
  (define ds '())
  (define vregs (core-fun-vregs fun))
  (define ids (map core-vreg-id vregs))
  (unless (vreg-id-list-dense? ids)
    (set! ds (cons (diag "vreg ids are not dense 0..n-1" ids) ds)))
  (for ([v (in-list vregs)])
    (cond
      [(not (core-vreg? v))
       (set! ds (cons (diag "malformed vreg entry" v) ds))]
      [(not (type-register-allocatable? (core-vreg-type v)))
       (set! ds (cons (diag "vreg type is not register-allocatable" v) ds))]))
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
