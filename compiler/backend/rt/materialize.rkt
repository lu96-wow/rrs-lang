#lang racket/base

;; Materialize located inline asm.
;;
;; After assign, each asm binding has a physical-register or spill-slot home.
;; This pass:
;;   - maps register-home bindings directly to physical registers;
;;   - assigns disjoint emitter scratch registers to spill-home bindings;
;;   - inserts explicit 8-byte fill/spill moves around the asm;
;;   - rewrites raw instruction operands from asm-names to physical registers;
;;   - produces a final asm descriptor carrying only effects + raw instructions.
;;
;; Fixed temp bindings are unspillable and must already have their pinned home.

(provide materialize-located-program
         materialize-located-program/raw
         materialize-function)

(require racket/list
         racket/vector
         "../../common/diagnostics.rkt"
         "../../lang/rt/diagnostic.rkt"
         "ir.rkt"
         "assign.rkt"
         "../rv64/target.rkt")

(define current-materialize-loc (make-parameter #f))

(define (materialize-error fmt . args)
  (rt-error 'rt-materialize (apply format fmt args)
            (current-materialize-loc)))

(define (binding-loc b)
  (cond
    [(lir-asm-in? b) (lir-asm-in-vreg b)]
    [(lir-asm-out? b) (lir-asm-out-vreg b)]
    [(lir-asm-inout? b) (lir-asm-inout-vreg b)]
    [(lir-asm-temp? b) (lir-asm-temp-vreg b)]
    [else (materialize-error "invalid asm binding: ~s" b)]))

(define (binding-name b)
  (cond
    [(lir-asm-in? b) (lir-asm-in-asm-name b)]
    [(lir-asm-out? b) (lir-asm-out-asm-name b)]
    [(lir-asm-inout? b) (lir-asm-inout-asm-name b)]
    [(lir-asm-temp? b) (lir-asm-temp-asm-name b)]
    [else (materialize-error "invalid asm binding: ~s" b)]))

(define (preg-home? loc)
  (and (lir-preg? loc) #t))

(define (canonical-preg-name loc)
  (unless (lir-preg? loc)
    (materialize-error "expected physical register home, got ~s" loc))
  (rv64-canonical-preg (lir-preg-name loc)))

(define (rewrite-raw-operand o name->reg)
  (cond
    [(symbol? o)
     (cond
       [(hash-has-key? name->reg o) (hash-ref name->reg o)]
       [(memq o '(x0 zero)) 'zero]
       [else o])] ; CSR name or other assembler symbol
    [(exact-integer? o) o]
    [else o]))

(define (materialize-asm-desc desc loc fn-name)
  (define binds (lir-asm-descriptor-bindings desc))
  (define fixed (lir-asm-descriptor-fixed desc))
  (define name->reg (make-hasheq))
  ;; Registers already occupied in this asm: register-home bindings and fixed
  ;; pins.  Scratch selection must avoid all of them.
  (define used-rev '())
  (define fixed-pregs
    (for/list ([fr (in-vector fixed)])
      (define p (lir-asm-fixed-preg fr))
      (rv64-canonical-preg p)))
  (for ([p (in-list fixed-pregs)])
    (set! used-rev (cons p used-rev)))

  ;; First collect register-home bindings and validate fixed temps.
  (define slot-bindings '())
  (for ([b (in-vector binds)])
    (define ln (binding-loc b))
    (define nm (binding-name b))
    (cond
      [(preg-home? ln)
       (define p (canonical-preg-name ln))
       (hash-set! name->reg nm p)
       (unless (member p used-rev)
         (set! used-rev (cons p used-rev)))]
      [(lir-slot-op? ln)
       (when (lir-asm-temp? b)
         ;; A fixed temp cannot spill; a non-fixed temp may spill but needs no
         ;; slot load/store around the asm because it only lives inside asm.
         (void))
       (set! slot-bindings (append slot-bindings (list b)))]
      [else
       (materialize-error "~a: asm binding ~a has invalid home ~s"
                         fn-name nm ln)]))

  ;; Validate each fixed pin corresponds to a temp whose home is that register.
  (for ([fr (in-vector fixed)])
    (define p (rv64-canonical-preg (lir-asm-fixed-preg fr)))
    (define home (lir-asm-fixed-vreg fr))
    (unless (preg-home? home)
      (materialize-error "~a: fixed asm temp lost its register home: ~s"
             fn-name home))
    (unless (eq? (canonical-preg-name home) p)
      (materialize-error
       "~a: fixed asm temp home ~a does not match pin ~a"
       fn-name (canonical-preg-name home) p)))

  ;; Assign one disjoint scratch register to every spill-home binding.
  ;;
  ;; Post-asm slot stores may need an address temp (large frame offsets), and
  ;; emit-mov! chooses t3/t4 as that temp.  Do not assign both t3 and t4 to
  ;; externally visible output bindings, otherwise spilling one would clobber
  ;; another pending output value.  If t4 is used by an output, its post-mov
  ;; is emitted first while t3 is guaranteed free.
  (define pre-movs '())
  (define post-entries '()) ; list of (cons scratch mov)
  (define external-output-pregs '())
  (for ([b (in-list slot-bindings)])
    (define nm (binding-name b))
    (define ln (binding-loc b))
    (define external-output?
      (and (not (lir-asm-temp? b))
           (or (lir-asm-out? b) (lir-asm-inout? b))))
    (define scratch
      (for/first ([r (in-list rv64-emitter-scratch-registers)]
                  #:unless (member r used-rev)
                  #:unless (memq r rv64-relax-scratch-registers)
                  #:unless
                  (and external-output?
                       (let ([other (if (eq? r R-t3) R-t4 R-t3)])
                         (and (or (eq? r R-t3) (eq? r R-t4))
                              (member other external-output-pregs)))))
        r))
    (unless scratch
      (materialize-error
       "~a: not enough scratch registers to materialize asm binding ~a"
       fn-name nm))
    (set! used-rev (cons scratch used-rev))
    (when external-output?
      (set! external-output-pregs (cons scratch external-output-pregs)))
    (hash-set! name->reg nm scratch)
    (define sid (lir-slot-op-id ln))
    (define in? (or (lir-asm-in? b) (lir-asm-inout? b)))
    (define out? (or (lir-asm-out? b) (lir-asm-inout? b)))
    ;; Fill before asm for inputs; spill after asm for outputs.  A spilled temp
    ;; is internal to the asm, so it needs neither fill nor spill.
    (when (and in? (not (lir-asm-temp? b)))
      (set! pre-movs
            (append pre-movs
                    (list (lir-mov (lir-preg scratch)
                                   (lir-slot-op sid)
                                   loc)))))
    (when (and out? (not (lir-asm-temp? b)))
      (set! post-entries
            (append post-entries
                    (list (cons scratch
                                (lir-mov (lir-slot-op sid)
                                         (lir-preg scratch)
                                         loc)))))))
  (define post-movs
    (append
     (for/list ([e (in-list post-entries)] #:when (eq? (car e) R-t4))
       (cdr e))
     (for/list ([e (in-list post-entries)] #:unless (eq? (car e) R-t4))
       (cdr e))))

  (define new-instrs
    (for/vector ([ri (in-vector (lir-asm-descriptor-instrs desc))])
      (define raw-ops (lir-asm-instr-operands ri))
      (define new-ops
        (for/vector ([o (in-vector raw-ops)])
          (rewrite-raw-operand o name->reg)))
      (lir-asm-instr (lir-asm-instr-op ri) new-ops (lir-asm-instr-loc ri))))

  (define final-desc
    (lir-asm-descriptor #() #()
                        (lir-asm-descriptor-effects desc)
                        new-instrs))
  (values pre-movs final-desc post-movs))

(define (materialize-function lf)
  (define fn (located-function-function lf))
  (define fname (lir-function-name fn))
  (define changed? #f)
  (define new-blocks
    (for/vector ([b (in-vector (lir-function-blocks fn))])
      (define new-instrs
        (append*
         (for/list ([inst (in-vector (lir-block-instrs b))])
           (cond
             [(lir-asm? inst)
              (set! changed? #t)
              (define loc (lir-asm-loc inst))
              (define-values (pre fdesc post)
                (parameterize ([current-materialize-loc loc])
                  (materialize-asm-desc (lir-asm-desc inst) loc fname)))
              (append pre (list (lir-asm fdesc loc)) post)]
             [else (list inst)]))))
      (lir-block (lir-block-label b)
                 (list->vector new-instrs)
                 (lir-block-term b))))
  (if (not changed?)
      lf
      (let ([new-fn
             (lir-function (lir-function-name fn)
                           (lir-function-nparams fn)
                           (lir-function-ret-type fn)
                           (lir-function-nvregs fn)
                           (lir-function-slots fn)
                           (lir-function-sret-param? fn)
                           new-blocks
                           (lir-function-loc fn))])
        (struct-copy located-function lf [function new-fn]))))

(define (materialize-located-program-impl program)
  (unless (located-program? program)
    (materialize-error "expected located-program, got ~s" program))
  (located-program (located-program-entry program)
                   (for/vector ([lf (in-vector (located-program-functions program))])
                     (materialize-function lf))
                   (located-program-globals program)))

(define (materialize-located-program/raw program)
  (run-rt-pass (lambda () (materialize-located-program-impl program))))

(define (materialize-located-program program)
  (define-values (out diags) (materialize-located-program/raw program))
  (when (pair? diags)
    (raise-diagnostics! diags))
  out)
