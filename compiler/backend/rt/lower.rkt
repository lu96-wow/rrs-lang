#lang racket/base

;; Typed rt AST -> rt LIR.
;;
;; This pass builds normal-form basic blocks (each block has exactly one
;; terminator) and explicit `lir-param` definitions at function entry so entry
;; live-in is empty.  Module initialization functions and the `%rt-start`
;; wrapper are synthesized here, exactly as ABI boot expects.

(provide lower-rt-program
         lower-rt-function)

(require racket/list
         racket/vector
         "../../lang/rt/ast.rkt"
         "ir.rkt")

(define start-name '%rt-start)

;; Static scalar literal detection for global data/bss placement.  #f means
;; the global needs a runtime module-init store.
(define (global-literal g)
  (define init (rt-global-init g))
  (cond
    [(rt-int? init) (rt-int-value init)]
    [(rt-bool? init) (if (rt-bool-value init) 1 0)]
    [(rt-char? init) (rt-char-code init)]
    [(rt-void? init) 0]
    [else #f]))

(define (make-module-init-fn m)
  (define gs (rt-module-globals m))
  (define body
    (vector-append
     (for/vector ([g (in-vector gs)]
                  #:when (not (exact-integer? (global-literal g))))
       (rt-global-set! (rt-global-name g)
                       (rt-global-init g)
                       (rt-global-type g)))
     (vector (rt-return #f))))
  (rt-function (rt-module-init-name m) #() 'void body))

(define (make-start-fn entry-name entry-ret modules)
  (define init-calls
    (for/vector ([m (in-vector modules)])
      (rt-call (rt-module-init-name m) #() 'void)))
  (define entry-call (rt-call entry-name #() entry-ret))
  (define body
    (if (eq? entry-ret 'void)
        (vector-append init-calls (vector entry-call (rt-return #f)))
        (vector-append init-calls (vector (rt-return entry-call)))))
  (rt-function start-name #() entry-ret body))

(define (lower-rt-program program)
  (unless (rt-program? program)
    (error 'lower "expected rt-program, got ~s" program))
  (define user-functions (rt-program-functions program))
  (define entry-name (rt-program-entry program))
  (define entry-fn
    (for/first ([f (in-vector user-functions)]
                #:when (eq? (rt-function-name f) entry-name))
      f))
  (unless entry-fn
    (error 'lower "entry function ~a not found" entry-name))
  (when (> (vector-length (rt-function-params entry-fn)) 0)
    (error 'lower "entry function ~a must not take parameters" entry-name))
  (define entry-ret (rt-function-ret entry-fn))
  (define modules (rt-program-modules program))
  (define init-functions
    (for/vector ([m (in-vector modules)])
      (make-module-init-fn m)))
  (define start-fn (make-start-fn entry-name entry-ret modules))
  (define all-ast-functions
    (vector-append user-functions init-functions (vector start-fn)))
  (define lir-functions
    (for/vector ([f (in-vector all-ast-functions)])
      (lower-rt-function f)))
  (define globals
    (for/vector ([g (in-vector (rt-program-globals program))])
      (lir-global (rt-global-name g)
                  (rt-global-type g)
                  (global-literal g))))
  (lir-program start-name lir-functions globals))

;; ---------------------------------------------------------------------------
;; function lowering

(define (lower-rt-function f)
  (define fn-name (rt-function-name f))
  (define params (rt-function-params f))
  (define nparams (vector-length params))
  (define blocks-rev '())
  (define current-label #f)
  (define current-instrs-rev '())
  (define next-vreg nparams)
  (define label-counter 0)

  (define (active?) (and current-label #t))
  (define (require-active who)
    (unless (active?)
      (error 'lower "internal error: ~a emitted in inactive block of ~a"
             who fn-name)))

  (define (fresh-vreg!)
    (define id next-vreg)
    (set! next-vreg (add1 id))
    (vreg id))

  (define (fresh-block-label! tag)
    (define l (string->symbol
               (format "rt_lir_~a_~a_~a" fn-name tag label-counter)))
    (set! label-counter (add1 label-counter))
    l)

  (define (emit! inst)
    (require-active 'emit!)
    (unless (lir-instruction? inst)
      (error 'lower "internal error: ~s is not a LIR instruction" inst))
    (set! current-instrs-rev (cons inst current-instrs-rev)))

  (define (start-block! label)
    (when (active?)
      (error 'lower "internal error: starting block ~a while ~a is active"
             label current-label))
    (set! current-label label)
    (set! current-instrs-rev '()))

  (define (terminate! term)
    (require-active 'terminate!)
    (unless (lir-terminator? term)
      (error 'lower "internal error: ~s is not a LIR terminator" term))
    (set! blocks-rev
          (cons (lir-block current-label
                           (list->vector (reverse current-instrs-rev))
                           term)
                blocks-rev))
    (set! current-label #f)
    (set! current-instrs-rev '()))

  (define (lookup env id form)
    (hash-ref env id
              (lambda ()
                (error 'lower "unbound rt local id ~a in ~a (~s)"
                       id fn-name form))))

  (define (lower-arg e env)
    (define v (fresh-vreg!))
    (lower-expr e v env)
    v)

  ;; Lower arguments strictly left-to-right.  If an argument terminates
  ;; control flow, stop and return #f (no call/op will be emitted).
  (define (lower-args args env)
    (define n (vector-length args))
    (let loop ([i 0] [acc '()])
      (cond
        [(not (active?)) #f]
        [(= i n) (list->vector (reverse acc))]
        [else
         (define v (lower-arg (vector-ref args i) env))
         (loop (add1 i) (cons v acc))])))

  ;; Lower all expressions, discarding all but the last into dst (if dst is
  ;; #f, discard every expression).  Stops once a subexpression terminates.
  (define (lower-sequence exprs env dst)
    (define n (vector-length exprs))
    (cond
      [(zero? n)
       (when (and dst (active?))
         (emit! (lir-const dst 0)))]
      [else
       (for ([i (in-range (sub1 n))])
         (when (active?)
           (lower-arg (vector-ref exprs i) env)))
       (when (active?)
         (if dst
             (lower-expr (vector-ref exprs (sub1 n)) dst env)
             (lower-arg (vector-ref exprs (sub1 n)) env)))]))

  (define (lower-expr e dst env)
    (require-active 'lower-expr)
    (cond
      [(rt-int? e)
       (emit! (lir-const dst (rt-int-value e)))]
      [(rt-bool? e)
       (emit! (lir-const dst (if (rt-bool-value e) 1 0)))]
      [(rt-char? e)
       (emit! (lir-const dst (rt-char-code e)))]
      [(rt-void? e)
       (emit! (lir-const dst 0))]
      [(rt-string? e)
       (error 'lower "string literal materialization is not implemented yet")]
      [(rt-bytes? e)
       (error 'lower "bytes literal materialization is not implemented yet")]
      [(rt-vector? e)
       (error 'lower "vector literal materialization is not implemented yet")]
      [(rt-var? e)
       (define src (lookup env (rt-var-id e) e))
       (unless (and (vreg? src) (vreg? dst)
                    (= (vreg-id src) (vreg-id dst)))
         (emit! (lir-mov dst src)))]
      [(rt-prim? e)
       (define op (rt-prim-op e))
       (define type (rt-prim-type e))
       (define args (rt-prim-args e))
       (define argc (vector-length args))
       (cond
         [(= argc 1)
          (let ([a (lower-arg (vector-ref args 0) env)])
            (when (active?)
              (emit! (lir-unop op type dst a))))]
         [(= argc 2)
          (let ([a (lower-arg (vector-ref args 0) env)])
            (when (active?)
              (let ([b (lower-arg (vector-ref args 1) env)])
                (when (active?)
                  (emit! (lir-binop op type dst a b))))))]
         [else
          (error 'lower "unsupported primitive arity ~a for ~a" argc op)])]
      [(rt-call? e)
       (define argv (lower-args (rt-call-args e) env))
       (when (active?)
         (emit! (lir-call dst (rt-call-callee e) argv)))]
      [(rt-if? e)
       (define test-v (lower-arg (rt-if-test e) env))
       (when (active?)
         (define then-l (fresh-block-label! 'then))
         (define else-l (fresh-block-label! 'else))
         (define join-l (fresh-block-label! 'join))
         (terminate! (lir-branch 'bne test-v (imm 0) then-l else-l))
         (start-block! then-l)
         (lower-expr (rt-if-then e) dst env)
         (define then-fell? (active?))
         (when then-fell?
           (terminate! (lir-jump join-l)))
         (start-block! else-l)
         (lower-expr (rt-if-alt e) dst env)
         (define else-fell? (active?))
         (when else-fell?
           (terminate! (lir-jump join-l)))
         (when (or then-fell? else-fell?)
           (start-block! join-l)))]
      [(rt-when? e)
       (define test-v (lower-arg (rt-when-test e) env))
       (when (active?)
         (define then-l (fresh-block-label! 'when-then))
         (define join-l (fresh-block-label! 'when-end))
         (terminate! (lir-branch 'bne test-v (imm 0) then-l join-l))
         (start-block! then-l)
         (lower-sequence (rt-when-body e) env #f)
         (when (active?)
           (terminate! (lir-jump join-l)))
         (start-block! join-l)
         (emit! (lir-const dst 0)))]
      [(rt-while? e)
       (define head-l (fresh-block-label! 'while-head))
       (define body-l (fresh-block-label! 'while-body))
       (define end-l (fresh-block-label! 'while-end))
       (terminate! (lir-jump head-l))
       (start-block! head-l)
       (define test-v (lower-arg (rt-while-test e) env))
       (when (active?)
         (terminate! (lir-branch 'bne test-v (imm 0) body-l end-l))
         (start-block! body-l)
         (lower-sequence (rt-while-body e) env #f)
         (when (active?)
           (terminate! (lir-jump head-l)))
         (start-block! end-l)
         (emit! (lir-const dst 0)))]
      [(rt-begin? e)
       (lower-sequence (rt-begin-exprs e) env dst)]
      [(rt-let? e)
       (define bindings (rt-let-bindings e))
       (define nb (vector-length bindings))
       (define env*
         (let loop ([i 0] [env env])
           (cond
             [(= i nb) env]
             [(not (active?)) #f]
             [else
              (define b (vector-ref bindings i))
              (define v (fresh-vreg!))
              (lower-expr (rt-let-binding-init b) v env)
              (if (active?)
                  (loop (add1 i)
                        (hash-set env (rt-let-binding-id b) v))
                  #f)])))
       (when (and env* (active?))
         (lower-sequence (rt-let-body e) env* dst))]
      [(rt-set!? e)
       (define target (lookup env (rt-set!-id e) e))
       (define tmp (lower-arg (rt-set!-rhs e) env))
       (when (active?)
         (emit! (lir-mov target tmp))
         (emit! (lir-const dst 0)))]
      [(rt-global-ref? e)
       (emit! (lir-global-load dst (rt-global-ref-name e)))]
      [(rt-global-set!? e)
       (define tmp (lower-arg (rt-global-set!-rhs e) env))
       (when (active?)
         (emit! (lir-global-store (rt-global-set!-name e) tmp))
         (emit! (lir-const dst 0)))]
      [(rt-return? e)
       (define v (rt-return-value e))
       (cond
         [(not v)
          (terminate! (lir-ret #f))]
         [(rt-call? v)
          (define argv (lower-args (rt-call-args v) env))
          (when (active?)
            (terminate! (lir-tailcall (rt-call-callee v) argv)))]
         [else
          (define tmp (lower-arg v env))
          (when (active?)
            (terminate! (lir-ret tmp)))])]
      [else
       (error 'lower "unsupported rt AST expression in ~a: ~s" fn-name e)]))

  ;; Entry block and explicit parameter definitions.
  (start-block! (fresh-block-label! 'entry))
  (define env0
    (for/fold ([env (hash)]) ([p (in-vector params)] [i (in-naturals)])
      (define dst (vreg i))
      (emit! (lir-param dst i))
      (hash-set env (rt-param-id p) dst)))

  (define ret-type (rt-function-ret f))
  (define body (rt-function-body f))
  (define nb (vector-length body))
  (when (zero? nb)
    (error 'lower "function ~a has empty body" fn-name))
  (for ([i (in-range (sub1 nb))])
    (when (active?)
      (lower-arg (vector-ref body i) env0)))
  (when (active?)
    (define last-e (vector-ref body (sub1 nb)))
    (cond
      [(eq? ret-type 'void)
       (lower-arg last-e env0)
       (when (active?)
         (terminate! (lir-ret #f)))]
      [(eq? ret-type 'never)
       (lower-arg last-e env0)
       ;; A well-typed never body terminates; keep the invariant defensively.
       (when (active?)
         (terminate! (lir-ret #f)))]
      [else
       (define result (fresh-vreg!))
       (lower-expr last-e result env0)
       (when (active?)
         (terminate! (lir-ret result)))]))

  (when (active?)
    (error 'lower "internal error: function ~a has unterminated block" fn-name))
  (lir-function fn-name
                nparams
                ret-type
                next-vreg
                (list->vector (reverse blocks-rev))))
