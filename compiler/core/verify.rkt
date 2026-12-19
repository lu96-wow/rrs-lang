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
         "types.rkt"
         "boundary.rkt")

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
  (or (memq op '(call tailcall call-ptr tailcall-ptr tailcall-app tailcall-app-list
                 app app-list boundary-call
                 snapshot-capture resume-point resume-continuation
                 abort-to-prompt trap))
      (eq? op 'asm)
      (and (assq op op-schema) #t)))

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
    [(value target) (or (core-operand-vreg? arg)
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
    [(state) (core-operand-slot? arg)]
    [(const) (or (core-operand-imm? arg)
                 (core-operand-global? arg)
                 (core-operand-code? arg))]
    [(imm) (core-operand-imm? arg)]
    [(code) (core-operand-code? arg)]
    [(global) (core-operand-global? arg)]
    [(label) (core-label? arg)]
    [(type) (type? arg)]
    [(sig) (call-abi-sig? arg)]
    [(op cc) (symbol? arg)]
    [(asm) #t]
    [else #t]))

;; ---------------------------------------------------------------------------
;; asm shape

(define (asm-field-present? instr key)
  (and (assq key (cddr instr)) #t))

(define valid-asm-modes '(in out inout temp))

(define (check-asm-instrs instr)
  (for/fold ([ds '()]) ([pair (in-list (core-asm-instrs instr))])
    (cond
      [(not (and (list? pair)
                 (= 2 (length pair))
                 (list? (car pair))
                 (pair? (car pair))
                 (symbol? (caar pair))))
       (cons (diag "asm instruction must be (datum src)" pair) ds)]
      [(asm-datum-has-vreg? (car pair))
       (cons (diag "asm raw instruction contains a vreg operand"
                   (car pair))
             ds)]
      [else ds])))

(define (check-asm-bind instr n)
  (for/fold ([ds '()]) ([b (in-list (core-asm-bind instr))])
    (if (and (list? b)
             (= 3 (length b))
             (symbol? (car b))
             (exact-nonnegative-integer? (cadr b))
             (< (cadr b) n)
             (memq (caddr b) valid-asm-modes))
        ds
        (cons (diag "malformed asm bind entry" b) ds))))

(define (check-asm-fixed instr n)
  (for/fold ([ds '()]) ([f (in-list (core-asm-fixed instr))])
    (if (and (list? f)
             (= 2 (length f))
             (exact-nonnegative-integer? (car f))
             (< (car f) n)
             (symbol? (cadr f)))
        ds
        (cons (diag "malformed asm fixed-reg entry" f) ds))))

(define (check-asm-id-list who ids n ds)
  (for/fold ([ds ds]) ([id (in-list ids)])
    (if (and (exact-nonnegative-integer? id) (< id n))
        ds
        (cons (diag (format "~a: vreg id out of range" who) id) ds))))

(define (check-asm-shape instr n final?)
  (define ds '())
  (define (add! d) (set! ds (cons d ds)))
  (define (add-list! new) (set! ds (append new ds)))
  (cond
    [final?
     (for ([key (in-list '(bind fixed reads writes))])
       (when (asm-field-present? instr key)
         (add! (diag (format "final asm still has ~a" key) instr))))
     (unless (asm-field-present? instr 'effects)
       (add! (diag "final asm has no effects field" instr)))
     (unless (asm-field-present? instr 'instrs)
       (add! (diag "final asm has no instrs field" instr)))
     (add-list! (check-asm-instrs instr))]
    [else
     (for ([key (in-list '(bind fixed effects reads writes instrs))])
       (unless (asm-field-present? instr key)
         (add! (diag (format "asm has no ~a field" key) instr))))
     (add-list! (check-asm-bind instr n))
     (add-list! (check-asm-fixed instr n))
     (set! ds (check-asm-id-list 'asm-reads (core-asm-reads instr) n ds))
     (set! ds (check-asm-id-list 'asm-writes (core-asm-writes instr) n ds))
     (for ([e (in-list (core-asm-effects instr))])
       (unless (symbol? e)
         (add! (diag "asm effect must be a symbol" e))))
     (add-list! (check-asm-instrs instr))
     ;; Recompute reads/writes from the raw instructions and compare.
     (with-handlers ([exn:fail?
                      (lambda (e)
                        (add! (diag "asm analysis failed"
                                    (exn-message e))))])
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
       (add-list! diags)
       (unless (equal? reads (core-asm-reads instr))
         (add! (diag "asm reads do not match raw instructions"
                     (list 'expected reads 'got (core-asm-reads instr)))))
       (unless (equal? writes (core-asm-writes instr))
         (add! (diag "asm writes do not match raw instructions"
                     (list 'expected writes 'got (core-asm-writes instr))))))])
  (reverse ds))

(define (check-instr-shape instr n nslots labels final?)
  (define op (core-instr-op instr))
  (cond
    [(eq? op 'asm) (check-asm-shape instr n final?)]
    [else
     (define args (core-instr-args instr))
     (define nargs (length args))
     (define ds '())
     (define (add! d) (set! ds (cons d ds)))
     (unless (known-op? op)
       (add! (diag (format "unknown op ~a" op) instr)))
     (cond
       [(eq? op 'call)
        (when (< nargs 3)
          (add! (diag "call needs dst, code, and ret label" instr)))]
       [(eq? op 'app)
        (when (< nargs 3)
          (add! (diag "app needs dst, rator, and ret label" instr)))]
       [(eq? op 'app-list)
        (when (< nargs 4)
          (add! (diag "app-list needs dst, rator, args-list, and ret label"
                      instr)))]
       [(eq? op 'tailcall)
        (when (< nargs 1)
          (add! (diag "tailcall needs a code operand" instr)))]
       [(eq? op 'tailcall-app)
        (when (< nargs 2)
          (add! (diag "tailcall-app needs a rator operand and label" instr)))]
       [(eq? op 'tailcall-app-list)
        (when (< nargs 3)
          (add! (diag "tailcall-app-list needs rator, args list, and label"
                      instr)))]
       [(eq? op 'call-ptr)
        (when (< nargs 4)
          (add! (diag "call-ptr needs dst, target, sig, and ret label" instr)))
        (when (>= nargs 4)
          (define sig (instr-arg instr 2))
          (when (call-abi-sig? sig)
            (unless (= (length sig) (- nargs 4))
              (add! (diag "call-ptr argument count does not match sig" instr)))))]
       [(eq? op 'boundary-call)
        (when (< nargs 6)
          (add! (diag "boundary-call needs dst, code, sig, flags, state, and ret label"
                      instr)))
        (when (>= nargs 6)
          (define sig (instr-arg instr 2))
          (unless (boundary-sig-valid? sig)
            (add! (diag "boundary-call sig must be a list of (raw <width>) shapes"
                        instr)))
          (when (boundary-sig-valid? sig)
            (unless (= (length sig) (- nargs 6))
              (add! (diag "boundary-call argument count does not match sig"
                          instr))))
          (define flags (instr-arg instr 3))
          (unless (boundary-flags-valid? flags)
            (add! (diag "boundary-call flags must be a subset of (leaf may-gc?)"
                        instr)))
          (define state (instr-arg instr 4))
          (unless (core-operand-slot? state)
            (add! (diag "boundary-call state operand must be a frame slot"
                        instr))))]
       [(eq? op 'tailcall-ptr)
        (when (< nargs 2)
          (add! (diag "tailcall-ptr needs target and sig" instr)))
        (when (>= nargs 2)
          (define sig (instr-arg instr 1))
          (when (call-abi-sig? sig)
            (unless (= (length sig) (- nargs 2))
              (add! (diag "tailcall-ptr argument count does not match sig" instr)))))]
       [(eq? op 'snapshot-capture)
        (unless (= nargs 4)
          (add! (diag "snapshot-capture needs dst, off, top-end, resume-code"
                      instr)))]
       [(eq? op 'resume-point)
        (unless (= nargs 1)
          (add! (diag "resume-point needs dst slot" instr)))]
       [(eq? op 'resume-continuation)
        (unless (= nargs 2)
          (add! (diag "resume-continuation needs k and value" instr)))]
       [(eq? op 'abort-to-prompt)
        (unless (= nargs 2)
          (add! (diag "abort-to-prompt needs prompt and value" instr)))]
       [(eq? op 'trap)
        (unless (= nargs 0)
          (add! (diag "trap takes no operands" instr)))]
       [else
        (define entry (op-schema-ref op))
        (when entry
          (define max-pos
            (for/fold ([m -1]) ([p (in-list (cdr entry))])
              (max m (car p))))
          (unless (= nargs (add1 max-pos))
            (add! (diag (format "~a expects ~a operands, got ~a"
                                op (add1 max-pos) nargs)
                        instr))))])
     (when (known-op? op)
       (for ([arg (in-list args)] [pos (in-naturals)])
         (define role (instr-role op pos nargs))
         (unless (operand-shape-ok? role arg final?)
           (add! (diag (format "~a: operand ~a has wrong shape for role ~a"
                               op pos role)
                       arg)))
         (set! ds (check-vreg-id n arg (format "~a" op) ds))
         (set! ds (check-slot-id nslots arg (format "~a" op) ds))))
     ds]))

(define (vreg-id-list-dense? ids)
  (equal? ids (range (length ids))))

(define (verify-fun-vregs fun)
  (define vregs (core-fun-vregs fun))
  (define ids (map core-vreg-id vregs))
  (define ds
    (if (vreg-id-list-dense? ids)
        '()
        (list (diag "vreg ids are not dense 0..n-1" ids))))
  (for/fold ([ds ds]) ([v (in-list vregs)])
    (cond
      [(not (core-vreg? v))
       (cons (diag "malformed vreg entry" v) ds)]
      [(not (type-register-allocatable? (core-vreg-type v)))
       (cons (diag "vreg type is not register-allocatable" v) ds)]
      [else ds])))

(define (verify-fun-slots fun)
  (define slots (core-fun-slots fun))
  (define ids (map core-slot-id slots))
  (define ds
    (if (vreg-id-list-dense? ids)
        '()
        (list (diag "slot ids are not dense 0..n-1" ids))))
  (for/fold ([ds ds]) ([p (in-list (core-fun-params fun))])
    (if (and (core-param? p)
             (exact-nonnegative-integer? (core-param-slot p))
             (< (core-param-slot p) (length slots)))
        ds
        (cons (diag "parameter slot does not exist" p) ds))))

(define (block-target-labels t)
  (case (core-instr-op t)
    [(jump) (list (instr-arg t 0))]
    [(brz brnz) (list (instr-arg t 1) (instr-arg t 2))]
    [else '()]))

(define (verify-fun-blocks fun)
  (define blocks (core-fun-blocks fun))
  (define labels (map core-block-label blocks))
  (define ds '())
  (define (add! d) (set! ds (cons d ds)))
  (unless (pair? blocks)
    (add! (diag "function has no blocks" (core-fun-label fun))))
  (unless (member (core-fun-entry fun) labels)
    (add! (diag "entry label does not exist" (core-fun-entry fun))))
  (unless (= (length labels) (length (remove-duplicates labels)))
    (add! (diag "duplicate block labels" labels)))
  (for ([b (in-list blocks)])
    (unless (core-block? b)
      (add! (diag "malformed block" b)))
    (unless (core-term? (core-block-term b))
      (add! (diag "block terminator is missing or not a terminator"
                  (core-block-label b))))
    (for ([i (in-list (core-block-instrs b))])
      (when (core-term? i)
        (add! (diag "terminator appears in instrs list"
                    (core-block-label b)))))
    (define t (core-block-term b))
    (when (core-term? t)
      (for ([target (in-list (block-target-labels t))])
        (unless (member target labels)
          (add! (diag "branch target does not exist" target))))))
  ds)

(define (verify-defs fun)
  (define n (core-fun-nvregs fun))
  (define defs (make-vector n #f))
  (for ([instr (in-list (core-fun-instrs fun))])
    (for ([v (in-list (instr-writes instr))])
      (when (< v n) (vector-set! defs v #t))))
  (for/fold ([ds '()]) ([v (in-range n)])
    (if (vector-ref defs v)
        ds
        (cons (diag "vreg has no definition" v) ds))))

(define (verify-scheme-fun fun)
  (define ds '())
  (define (add! msg form)
    (set! ds (cons (diag msg form) ds)))
  (define meta (core-fun-scheme-meta fun))
  (unless meta
    (add! "malformed scheme metadata" (core-fun-meta fun)))
  (when meta
    (define n-param (core-scheme-meta-n-param meta))
    (define n-env (core-scheme-meta-n-env meta))
    (unless (= (+ n-param n-env) (length (core-fun-params fun)))
      (add! "scheme n-param + n-env does not match params" meta)))
  (for ([sl (in-list (core-fun-slots fun))])
    (unless (memq (core-slot-kind sl) '(raw value ptr))
      (add! "scheme slot kind must be raw/value/ptr" sl)))
  (for ([vr (in-list (core-fun-vregs fun))])
    (unless (memq (core-vreg-kind vr) '(value ptr raw))
      (add! "scheme vreg kind must be value/ptr/raw" vr)))
  (reverse ds))

(define (verify-fun fun final?)
  (define n (core-fun-nvregs fun))
  (define nslots (core-fun-nslots fun))
  (define labels (map core-block-label (core-fun-blocks fun)))
  (append
   (if final? '() (verify-fun-vregs fun))
   (verify-fun-slots fun)
   (verify-fun-blocks fun)
   (if final? '() (verify-defs fun))
   (if (and (not final?) (core-fun-scheme? fun))
       (verify-scheme-fun fun)
       '())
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
