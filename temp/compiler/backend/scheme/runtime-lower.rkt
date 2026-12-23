#lang racket/base

;; scheme-runtime AST -> scheme LIR (raw instructions).
;;
;; Runtime functions share the scheme 24B caller-built frame convention:
;; slot 0 is a reserved hidden self/scratch word, user raw parameters start at
;; slot 1, and the raw result returns in rv.  All locals are raw vregs; direct
;; calls reuse sl-call-direct so liveness/regalloc/assign/emit stay unified.

(provide (struct-out lowered-runtime-program)
         lower-scheme-runtime-program
         lower-runtime-function)

(require racket/list
         racket/vector
         "../../lang/scheme-runtime/ast.rkt"
         "lir.rkt")

(struct lowered-runtime-program (functions raw-globals exports)
  #:transparent)

(struct rstate
  (id arity nparams arities nvregs blocks-rev
      cur-label cur-instrs-rev active? next-site label-counter)
  #:mutable)

(define (fresh-vreg! st)
  (define id (rstate-nvregs st))
  (set-rstate-nvregs! st (add1 id))
  (sl-vreg id))

(define (fresh-site! st)
  (define s (rstate-next-site st))
  (set-rstate-next-site! st (add1 s))
  s)

(define (fresh-label! st tag)
  (define n (rstate-label-counter st))
  (set-rstate-label-counter! st (add1 n))
  (string->symbol (format "sr_~a_~a_~a" (rstate-id st) tag n)))

(define (require-active! st who)
  (unless (rstate-active? st)
    (error 'scheme-runtime-lower
           "internal error: ~a emitted in inactive block of ~a"
           who (rstate-id st))))

(define (emit! st inst)
  (require-active! st 'emit!)
  (set-rstate-cur-instrs-rev! st (cons inst (rstate-cur-instrs-rev st))))

(define (terminate! st term)
  (require-active! st 'terminate!)
  (define b (sl-block (rstate-cur-label st)
                      (list->vector (reverse (rstate-cur-instrs-rev st)))
                      term))
  (set-rstate-blocks-rev! st (cons b (rstate-blocks-rev st)))
  (set-rstate-active?! st #f)
  (set-rstate-cur-instrs-rev! st '()))

(define (start-block! st label)
  (when (rstate-active? st)
    (error 'scheme-runtime-lower
           "internal error: starting block ~a while another block is active in ~a"
           label (rstate-id st)))
  (set-rstate-cur-label! st label)
  (set-rstate-cur-instrs-rev! st '())
  (set-rstate-active?! st #t))

(define (lookup-var st env name)
  (hash-ref env name
            (lambda ()
              (error 'scheme-runtime-lower
                     "unbound runtime variable ~a in ~a"
                     name (rstate-id st)))))

(define (lower-const! st value)
  (define dst (fresh-vreg! st))
  (emit! st (sl-const dst value))
  (sl-vreg-id dst))

(define (lower-args! st args env)
  (define n (vector-length args))
  (let loop ([i 0] [acc '()])
    (cond
      [(not (rstate-active? st)) #f]
      [(= i n) (list->vector (reverse acc))]
      [else
       (define v (lower-expr! st (vector-ref args i) env))
       (if v (loop (add1 i) (cons (sl-vreg v) acc)) #f)])))

(define (lower-sequence! st exprs env)
  (define n (vector-length exprs))
  (cond
    [(zero? n) (lower-const! st 0)]
    [else
     (let loop ([i 0] [last #f])
       (cond
         [(not (rstate-active? st)) #f]
         [(= i n) last]
         [else
          (define v (lower-expr! st (vector-ref exprs i) env))
          (loop (add1 i) v)]))]))

(define (lower-expr! st e env)
  (cond
    [(sr-const? e)
     (lower-const! st (sr-const-value e))]
    [(sr-var? e)
     (lookup-var st env (sr-var-name e))]

    [(sr-let? e)
     (let ()
       (define-values (env* active?)
         (for/fold ([env env] [ok? #t])
                   ([b (in-vector (sr-let-bindings e))])
           (if (and ok? (rstate-active? st))
               (let ([v (lower-expr! st (cdr b) env)])
                 (if v
                     (let ([var (fresh-vreg! st)])
                       (emit! st (sl-mov var (sl-vreg v)))
                       (values (hash-set env (car b) (sl-vreg-id var)) #t))
                     (values env #f)))
               (values env #f))))
       (if active?
           (lower-expr! st (sr-let-body e) env*)
           #f))]

    [(sr-set!? e)
     (let ()
       (define v (lower-expr! st (sr-set!-expr e) env))
       (if v
           (let ([target (lookup-var st env (sr-set!-name e))])
             (emit! st (sl-mov (sl-vreg target) (sl-vreg v)))
             (lower-const! st 0))
           #f))]

    [(sr-begin? e)
     (lower-sequence! st (sr-begin-exprs e) env)]

    [(sr-if? e)
     (let ()
       (define test (lower-expr! st (sr-if-test e) env))
       (if (not test)
           #f
           (let ([then-l (fresh-label! st 'then)]
                 [else-l (fresh-label! st 'else)]
                 [join-l (fresh-label! st 'join)]
                 [res (fresh-vreg! st)])
             (terminate! st (sl-branch 'bne (sl-vreg test) (sl-imm 0)
                                       then-l else-l))
             (start-block! st then-l)
             (define tv (lower-expr! st (sr-if-then e) env))
             (when (and tv (rstate-active? st))
               (emit! st (sl-mov res (sl-vreg tv)))
               (terminate! st (sl-jump join-l)))
             (start-block! st else-l)
             (define ev (lower-expr! st (sr-if-alt e) env))
             (when (and ev (rstate-active? st))
               (emit! st (sl-mov res (sl-vreg ev)))
               (terminate! st (sl-jump join-l)))
             (start-block! st join-l)
             (sl-vreg-id res))))]

    [(sr-while? e)
     (let ([head-l (fresh-label! st 'whead)]
           [body-l (fresh-label! st 'wbody)]
           [exit-l (fresh-label! st 'wexit)])
       (terminate! st (sl-jump head-l))
       (start-block! st head-l)
       (define test (lower-expr! st (sr-while-test e) env))
       (if (not test)
           #f
           (begin
             (terminate! st (sl-branch 'bne (sl-vreg test) (sl-imm 0)
                                       body-l exit-l))
             (start-block! st body-l)
             (lower-expr! st (sr-while-body e) env)
             (when (rstate-active? st)
               (terminate! st (sl-jump head-l)))
             (start-block! st exit-l)
             (lower-const! st 0))))]

    [(sr-return? e)
     (let ()
       (define v (lower-expr! st (sr-return-value e) env))
       (when v
         (terminate! st (sl-ret (sl-vreg v))))
       #f)]

    [(sr-call? e)
     (let ()
       (define args (lower-args! st (sr-call-args e) env))
       (if (not args)
           #f
           (let* ([callee (sr-call-callee e)]
                  [arity (hash-ref (rstate-arities st) callee
                                   (lambda ()
                                     (error 'scheme-runtime-lower
                                            "unknown runtime function ~a in ~a"
                                            callee (rstate-id st))))])
             (unless (= (vector-length args) arity)
               (error 'scheme-runtime-lower
                      "runtime call ~a in ~a arity ~a != ~a"
                      callee (rstate-id st) (vector-length args) arity))
             (let ([full (vector-append (vector (sl-vreg 0)) args)]
                   [dst (fresh-vreg! st)]
                   [site (fresh-site! st)])
               (emit! st (sl-call-direct dst callee full site))
               (sl-vreg-id dst)))))]

    [(sr-prim? e)
     (let ()
       (define args (lower-args! st (sr-prim-args e) env))
       (if (not args)
           #f
           (let ([op (sr-prim-op e)]
                 [dst (fresh-vreg! st)])
             (case op
               [(add sub mul band bor bxor shl shr sar eq ne
                 ult ule ugt uge slt sle sgt sge)
                (unless (= (vector-length args) 2)
                  (error 'scheme-runtime-lower "binary raw op ~a arity" op))
                (emit! st (sl-raw-binop op dst
                                        (vector-ref args 0) (vector-ref args 1)))]
               [(neg bnot)
                (unless (= (vector-length args) 1)
                  (error 'scheme-runtime-lower "unary raw op ~a arity" op))
                (emit! st (sl-raw-unop op dst (vector-ref args 0)))]
               [else (error 'scheme-runtime-lower "unknown raw op ~a" op)])
             (sl-vreg-id dst))))]

    [(sr-label? e)
     (let ()
       (define dst (fresh-vreg! st))
       (emit! st (sl-raw-label dst (sr-label-label e)))
       (sl-vreg-id dst))]

    [(sr-reg? e)
     (let ()
       (define dst (fresh-vreg! st))
       (emit! st (sl-raw-reg dst (sr-reg-role e)))
       (sl-vreg-id dst))]

    [(sr-set-reg!? e)
     (let ()
       (define v (lower-expr! st (sr-set-reg!-value e) env))
       (if v
           (begin
             (emit! st (sl-raw-set-reg (sr-set-reg!-role e) (sl-vreg v)))
             (lower-const! st 0))
           #f))]

    [(sr-load64? e)
     (let ()
       (define addr (lower-expr! st (sr-load64-addr e) env))
       (if addr
           (let ([dst (fresh-vreg! st)])
             (emit! st (sl-raw-load dst (sl-vreg addr) (sr-load64-offset e)))
             (sl-vreg-id dst))
           #f))]

    [(sr-store64!? e)
     (let ()
       (define addr (lower-expr! st (sr-store64!-addr e) env))
       (if (not addr)
           #f
           (let ([v (lower-expr! st (sr-store64!-value e) env)])
             (if (not v)
                 #f
                 (begin
                   (emit! st (sl-raw-store (sl-vreg addr)
                                           (sr-store64!-offset e)
                                           (sl-vreg v)))
                   (lower-const! st 0))))))]

    [(sr-trap? e)
     (terminate! st (sl-trap (sr-trap-label e)))
     #f]

    [else (error 'scheme-runtime-lower "unsupported sr expression: ~s" e)]))

(define (lower-runtime-function f arities)
  (unless (sr-function? f)
    (error 'scheme-runtime-lower "expected sr-function, got ~s" f))
  (define id (sr-function-id f))
  (define params (sr-function-params f))
  (define arity (vector-length params))
  (define nparams (add1 arity)) ; slot 0 = reserved hidden self/scratch
  (define st (rstate id arity nparams arities nparams '() #f '() #f 0 0))
  (start-block! st (sl-entry-label id))
  ;; Explicit param definitions for hidden self + user params.
  (for ([i (in-range nparams)])
    (emit! st (sl-param (sl-vreg i) i)))
  (define env
    (for/hash ([p (in-vector params)] [i (in-naturals 1)])
      (values p i)))
  (define result (lower-expr! st (sr-function-body f) env))
  (when (rstate-active? st)
    (if result
        (terminate! st (sl-ret (sl-vreg result)))
        (terminate! st (sl-ret (sl-imm 0)))))
  (sl-function id nparams 0 (rstate-nvregs st)
               (list->vector (reverse (rstate-blocks-rev st)))))

(define (lower-scheme-runtime-program program)
  (unless (sr-program? program)
    (error 'scheme-runtime-lower "expected sr-program, got ~s" program))
  (define fns (sr-program-functions program))
  (define arities
    (for/hash ([f (in-vector fns)])
      (values (sr-function-id f) (vector-length (sr-function-params f)))))
  (define lir-fns
    (for/vector ([f (in-vector fns)])
      (lower-runtime-function f arities)))
  (lowered-runtime-program lir-fns
                           (sr-program-raw-globals program)
                           (sr-program-exports program)))
