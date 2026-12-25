#lang racket/base

;; Scheme Core IR -> scheme LIR (S2).
;;
;; Core IR is an expression tree; this pass flattens it into basic blocks and
;; dense virtual registers.  Every lexical local/parameter is a vreg with
;; multiple defs allowed; the hidden closure-self is param vreg 0.

(provide lower-scheme-lir-program
         lower-scheme-lir-function)

(require racket/list
         racket/vector
         "../../abi/api.rkt"
         "ir.rkt"
         "lir.rkt")

(struct lstate
  (id nvregs blocks-rev cur-label cur-instrs cur-open?
      next-site param-vregs next-label)
  #:mutable)

(define (fresh-vreg! st)
  (define id (lstate-nvregs st))
  (set-lstate-nvregs! st (add1 id))
  (sl-vreg id))

(define (fresh-site! st)
  (define s (lstate-next-site st))
  (set-lstate-next-site! st (add1 s))
  s)

(define (fresh-label! st tag)
  (define n (lstate-next-label st))
  (set-lstate-next-label! st (add1 n))
  (string->symbol (format "sc_~a_~a_~a" (lstate-id st) tag n)))

(define (emit-instr! st inst)
  (unless (lstate-cur-open? st)
    (error 'lower-scheme-lir "instruction emitted into closed block in ~a: ~s"
           (lstate-id st) inst))
  (set-lstate-cur-instrs! st (cons inst (lstate-cur-instrs st))))

(define (end-block! st term)
  (unless (lstate-cur-open? st)
    (error 'lower-scheme-lir "terminator emitted into closed block in ~a: ~s"
           (lstate-id st) term))
  (define b (sl-block (lstate-cur-label st)
                      (list->vector (reverse (lstate-cur-instrs st)))
                      term))
  (set-lstate-blocks-rev! st (cons b (lstate-blocks-rev st)))
  (set-lstate-cur-open?! st #f)
  (set-lstate-cur-instrs! st '()))

(define (start-block! st label)
  (when (lstate-cur-open? st)
    (error 'lower-scheme-lir "starting block ~a while ~a still open"
           label (lstate-cur-label st)))
  (set-lstate-cur-label! st label)
  (set-lstate-cur-instrs! st '())
  (set-lstate-cur-open?! st #t))

(define (emit-const-vreg! st value)
  (define dst (fresh-vreg! st))
  (emit-instr! st (sl-const dst value))
  dst)

(define unspecified-value abi-immediate-unspecified)
(define false-value abi-immediate-false)

(define (align8 n)
  (* 8 (quotient (+ n 7) 8)))

(define (pack-codepoint-words s)
  (define cps (list->vector (map char->integer (string->list s))))
  (define n (vector-length cps))
  (define nwords (quotient (+ (* 4 n) 7) 8))
  (for/list ([k (in-range nwords)])
    (define lo (if (< (* 2 k) n) (vector-ref cps (* 2 k)) 0))
    (define hi (if (< (+ (* 2 k) 1) n) (vector-ref cps (+ (* 2 k) 1)) 0))
    (bitwise-ior lo (arithmetic-shift hi 32))))

(define (pack-byte-words bs)
  (define n (bytes-length bs))
  (define nwords (quotient (+ n 7) 8))
  (for/list ([k (in-range nwords)])
    (for/fold ([w 0]) ([j (in-range 8)])
      (define idx (+ (* k 8) j))
      (if (< idx n)
          (bitwise-ior w (arithmetic-shift (bytes-ref bs idx) (* j 8)))
          w))))

(define (lower-args st args)
  (for/vector ([a (in-vector args)])
    (lower-expr st a)))

(define (lower-expr st e)
  (cond
    [(sc-const? e)
     (emit-const-vreg! st (sc-const-value e))]
    [(sc-core-string-lit? e)
     (define str (sc-core-string-lit-value e))
     (define len (string-length str))
     (define size (align8 (+ abi-string-header-bytes (* 4 len))))
     (define dst (fresh-vreg! st))
     (define site (fresh-site! st))
     (emit-instr! st (sl-obj-alloc dst (cons 'utf-string abi-object-flag-immutable)
                                   size site))
     (emit-instr! st (sl-store 'value (sl-imm (scheme-make-fixnum len)) dst
                               abi-string-length-offset))
     (for ([w (in-list (pack-codepoint-words str))] [k (in-naturals)])
       (emit-instr! st (sl-store 'raw (sl-imm w) dst
                                 (+ abi-string-data-offset (* 8 k)))))
     dst]
    [(sc-core-bytes-lit? e)
     (define bs (sc-core-bytes-lit-value e))
     (define len (bytes-length bs))
     (define size (align8 (+ abi-bytevector-header-bytes len)))
     (define dst (fresh-vreg! st))
     (define site (fresh-site! st))
     (emit-instr! st (sl-obj-alloc dst (cons 'bytevector abi-object-flag-immutable)
                                   size site))
     (emit-instr! st (sl-store 'value (sl-imm (scheme-make-fixnum len)) dst
                               abi-bytevector-length-offset))
     (for ([w (in-list (pack-byte-words bs))] [k (in-naturals)])
       (emit-instr! st (sl-store 'raw (sl-imm w) dst
                                 (+ abi-bytevector-data-offset (* 8 k)))))
     dst]
    [(sc-core-vector-lit? e)
     (define vals (lower-args st (sc-core-vector-lit-items e)))
     (define n (vector-length vals))
     (define size (+ abi-object-payload-offset (* 8 n)))
     (define dst (fresh-vreg! st))
     (define site (fresh-site! st))
     (emit-instr! st (sl-obj-alloc dst (cons 'vector abi-object-flag-immutable)
                                   size site))
     (for ([v (in-vector vals)] [i (in-naturals)])
       (emit-instr! st (sl-store 'value v dst
                                 (+ abi-vector-data-offset (* 8 i)))))
     dst]
    [(sc-local? e)
     (define slot (sc-local-slot e))
     (define pv (lstate-param-vregs st))
     (unless (and (>= slot 0) (< slot (vector-length pv)))
       (error 'lower-scheme-lir "local slot ~a out of range in ~a"
              slot (lstate-id st)))
     (vector-ref pv slot)]
    [(sc-free? e)
     (define dst (fresh-vreg! st))
     (define self (vector-ref (lstate-param-vregs st) 0))
     (emit-instr! st (sl-free-load dst self (sc-free-index e)))
     dst]
    [(sc-global-ref? e)
     (define dst (fresh-vreg! st))
     (emit-instr! st (sl-global-load dst (sc-global-ref-id e)))
     dst]
    [(sc-global-set!? e)
     (define v (lower-expr st (sc-global-set!-value e)))
     (emit-instr! st (sl-global-store (sc-global-set!-id e) v))
     (emit-const-vreg! st unspecified-value)]
    [(sc-set-local!? e)
     (define v (lower-expr st (sc-set-local!-value e)))
     (define slot (sc-set-local!-slot e))
     (define pv (lstate-param-vregs st))
     (unless (and (>= slot 0) (< slot (vector-length pv)))
       (error 'lower-scheme-lir "set-local! slot ~a out of range in ~a"
              slot (lstate-id st)))
     (emit-instr! st (sl-mov (vector-ref pv slot) v))
     (emit-const-vreg! st unspecified-value)]
    [(sc-box-alloc? e)
     (define init (lower-expr st (sc-box-alloc-init e)))
     (define dst (fresh-vreg! st))
     (define site (fresh-site! st))
     (emit-instr! st (sl-box-alloc dst init site))
     dst]
    [(sc-box-ref? e)
     (define box (lower-expr st (sc-box-ref-box e)))
     (define dst (fresh-vreg! st))
     (emit-instr! st (sl-box-ref dst box))
     dst]
    [(sc-box-set!? e)
     (define box (lower-expr st (sc-box-set!-box e)))
     (define v (lower-expr st (sc-box-set!-value e)))
     (emit-instr! st (sl-box-set! box v))
     (emit-const-vreg! st unspecified-value)]
    [(sc-closure? e)
     (define fvs
       (for/vector ([fv (in-vector (sc-closure-free-vals e))])
         (lower-expr st fv)))
     (define dst (fresh-vreg! st))
     (define site (fresh-site! st))
     (emit-instr! st (sl-closure-alloc dst (sc-closure-fn-id e) fvs site))
     dst]
    [(sc-if? e)
     (define test (lower-expr st (sc-if-test e)))
     (define res (fresh-vreg! st))
     (define then-l (fresh-label! st 'then))
     (define else-l (fresh-label! st 'else))
     (define join-l (fresh-label! st 'join))
     (end-block! st (sl-branch 'bne test (sl-imm false-value) then-l else-l))
     (start-block! st then-l)
     (define tv (lower-expr st (sc-if-then e)))
     (emit-instr! st (sl-mov res tv))
     (end-block! st (sl-jump join-l))
     (start-block! st else-l)
     (define ev (lower-expr st (sc-if-alt e)))
     (emit-instr! st (sl-mov res ev))
     (end-block! st (sl-jump join-l))
     (start-block! st join-l)
     res]
    [(sc-begin? e)
     (define xs (sc-begin-exprs e))
     (define n (vector-length xs))
     (cond
       [(zero? n) (emit-const-vreg! st unspecified-value)]
       [else
        (for ([i (in-range (sub1 n))])
          (lower-expr st (vector-ref xs i)))
        (lower-expr st (vector-ref xs (sub1 n)))])]
    [(sc-prim? e)
     (define op (sc-prim-op e))
     (define args (lower-args st (sc-prim-args e)))
     (case op
       [(%capture-continuation)
        (unless (zero? (vector-length args))
          (error 'lower-scheme-lir "%capture-continuation expects 0 args in ~a"
                 (lstate-id st)))
        (define dst (fresh-vreg! st))
        (define site (fresh-site! st))
        (emit-instr! st (sl-capture dst site))
        dst]
       [(%capture-delimited-continuation)
        (unless (= (vector-length args) 1)
          (error 'lower-scheme-lir
                 "%capture-delimited-continuation expects 1 arg in ~a"
                 (lstate-id st)))
        (define dst (fresh-vreg! st))
        (define site (fresh-site! st))
        (emit-instr! st (sl-capture-delimited dst (vector-ref args 0) site))
        dst]
       [(%resume-continuation)
        (unless (= (vector-length args) 2)
          (error 'lower-scheme-lir "%resume-continuation expects 2 args in ~a"
                 (lstate-id st)))
        (emit-instr! st (sl-resume (vector-ref args 0) (vector-ref args 1)))
        (emit-const-vreg! st unspecified-value)]
       [(%call-with-prompt)
        (unless (= (vector-length args) 2)
          (error 'lower-scheme-lir "%call-with-prompt expects 2 args in ~a"
                 (lstate-id st)))
        (define dst (fresh-vreg! st))
        (define site (fresh-site! st))
        (emit-instr! st (sl-call-with-prompt dst (vector-ref args 0)
                                             (vector-ref args 1) site))
        dst]
       [(cons)
        (unless (= (vector-length args) 2)
          (error 'lower-scheme-lir "cons expects 2 args in ~a" (lstate-id st)))
        (define dst (fresh-vreg! st))
        (define site (fresh-site! st))
        (emit-instr! st (sl-obj-alloc dst 'pair abi-pair-size site))
        (emit-instr! st (sl-store 'value (vector-ref args 0) dst
                                  abi-pair-car-offset))
        (emit-instr! st (sl-store 'value (vector-ref args 1) dst
                                  abi-pair-cdr-offset))
        dst]
       [(%make-prompt)
        (unless (= (vector-length args) 5)
          (error 'lower-scheme-lir "%make-prompt expects 5 args in ~a"
                 (lstate-id st)))
        (define dst (fresh-vreg! st))
        (define site (fresh-site! st))
        (emit-instr! st (sl-obj-alloc dst 'prompt abi-prompt-size site))
        (emit-instr! st (sl-store 'value (vector-ref args 0) dst
                                  abi-prompt-tag-offset))
        (emit-instr! st (sl-store 'value (vector-ref args 1) dst
                                  abi-prompt-handler-offset))
        (emit-instr! st (sl-store 'value (vector-ref args 2) dst
                                  abi-prompt-parent-offset))
        (emit-instr! st (sl-store 'value (vector-ref args 3) dst
                                  abi-prompt-outer-k-offset))
        (emit-instr! st (sl-store 'value (vector-ref args 4) dst
                                  abi-prompt-entry-winders-offset))
        (emit-instr! st (sl-store 'value (sl-imm abi-immediate-null) dst
                                  abi-prompt-reserved-value-offset))
        ;; Boundary flags is a raw word; GC's prompt scanner stops before it.
        (emit-instr! st (sl-store 'value (sl-imm 0) dst
                                  abi-prompt-boundary-flags-offset))
        dst]
       [(%make-mark)
        (unless (= (vector-length args) 3)
          (error 'lower-scheme-lir "%make-mark expects 3 args in ~a"
                 (lstate-id st)))
        (define dst (fresh-vreg! st))
        (define site (fresh-site! st))
        (emit-instr! st (sl-obj-alloc dst 'mark abi-mark-size site))
        (emit-instr! st (sl-store 'value (vector-ref args 0) dst
                                  abi-mark-key-offset))
        (emit-instr! st (sl-store 'value (vector-ref args 1) dst
                                  abi-mark-val-offset))
        (emit-instr! st (sl-store 'value (vector-ref args 2) dst
                                  abi-mark-next-offset))
        dst]
       [(%make-winder %make-winder-clone)
        (define clone? (eq? op '%make-winder-clone))
        (define expected (if clone? 4 3))
        (unless (= (vector-length args) expected)
          (error 'lower-scheme-lir "~a expects ~a args in ~a"
                 op expected (lstate-id st)))
        (define dst (fresh-vreg! st))
        (define site (fresh-site! st))
        (emit-instr! st (sl-obj-alloc dst 'winder abi-winder-size site))
        (emit-instr! st (sl-store 'value (vector-ref args 0) dst
                                  abi-winder-before-offset))
        (emit-instr! st (sl-store 'value (vector-ref args 1) dst
                                  abi-winder-after-offset))
        (emit-instr! st (sl-store 'value (vector-ref args 2) dst
                                  abi-winder-parent-offset))
        (emit-instr! st (sl-store 'value
                                  (if clone?
                                      (vector-ref args 3)
                                      (sl-imm abi-immediate-null))
                                  dst abi-winder-origin-offset))
        (emit-instr! st (sl-store 'value (sl-imm 0) dst
                                  abi-winder-depth-offset))
        (define tmp (fresh-vreg! st))
        (emit-instr! st (sl-prim '%winder-compute-depth! tmp (vector dst)))
        dst]
       [(%make-vector %make-string %make-bytevector)
        (unless (= (vector-length args) 2)
          (error 'lower-scheme-lir "~a expects 2 args in ~a" op (lstate-id st)))
        (define dst (fresh-vreg! st))
        (define site (fresh-site! st))
        (define ty
          (case op
            [(%make-vector) 'vector]
            [(%make-string) 'utf-string]
            [else 'bytevector]))
        (emit-instr! st (sl-alloc-dyn dst ty (vector-ref args 0)
                                      (vector-ref args 1) site))
        dst]
       [(%make-hash-object)
        (unless (= (vector-length args) 2)
          (error 'lower-scheme-lir "%make-hash-object expects 2 args in ~a"
                 (lstate-id st)))
        (define dst (fresh-vreg! st))
        (define site (fresh-site! st))
        (emit-instr! st (sl-obj-alloc dst 'hash abi-hash-size site))
        (emit-instr! st (sl-store 'value (vector-ref args 0) dst
                                  abi-hash-buckets-offset))
        (emit-instr! st (sl-store 'value (sl-imm (scheme-make-fixnum 0)) dst
                                  abi-hash-count-offset))
        (emit-instr! st (sl-store 'value (vector-ref args 1) dst
                                  abi-hash-mode-offset))
        dst]
       [(%current-marks-bundle)
        (unless (= (vector-length args) 1)
          (error 'lower-scheme-lir "%current-marks-bundle expects 1 arg in ~a"
                 (lstate-id st)))
        (define dst (fresh-vreg! st))
        (define site (fresh-site! st))
        (emit-instr! st (sl-marks-bundle dst (vector-ref args 0) site))
        dst]
       [(%make-values-0 %make-values-2 %make-values-3 %make-values-4
         %make-values-5 %make-values-6 %make-values-7 %make-values-8)
        (define n (vector-length args))
        (define expected
          (case op
            [(%make-values-0) 0]
            [(%make-values-2) 2] [(%make-values-3) 3] [(%make-values-4) 4]
            [(%make-values-5) 5] [(%make-values-6) 6] [(%make-values-7) 7]
            [(%make-values-8) 8]
            [else (error 'lower-scheme-lir "bad values constructor ~a" op)]))
        (unless (= n expected)
          (error 'lower-scheme-lir "~a expects ~a args in ~a" op expected (lstate-id st)))
        (define dst (fresh-vreg! st))
        (define site (fresh-site! st))
        (define size (+ abi-values-header-bytes (* 8 expected)))
        (emit-instr! st (sl-obj-alloc dst 'values size site))
        (emit-instr! st (sl-store 'raw (sl-imm expected) dst
                                  abi-values-count-offset))
        (for ([i (in-range expected)])
          (emit-instr! st (sl-store 'value (vector-ref args i) dst
                                    (+ abi-values-data-offset (* 8 i)))))
        dst]
       [else
        (define dst (fresh-vreg! st))
        (emit-instr! st (sl-prim op dst args))
        dst])]
    [(sc-app? e)
     (define callee (lower-expr st (sc-app-callee e)))
     (define args (lower-args st (sc-app-args e)))
     (define dst (fresh-vreg! st))
     (define site (fresh-site! st))
     (emit-instr! st (sl-call dst callee args site))
     dst]
    [(sc-tail-app? e)
     (error 'lower-scheme-lir "tail-app in non-tail position in ~a" (lstate-id st))]
    [(sc-direct-app? e)
     (define self (lower-expr st (sc-direct-app-self e)))
     (define args (lower-args st (sc-direct-app-args e)))
     (define full-args
       (vector-append (vector self) args))
     (define dst (fresh-vreg! st))
     (define site (fresh-site! st))
     (emit-instr! st (sl-call-direct dst (sc-direct-app-fn-id e) full-args site))
     dst]
    [else
     (error 'lower-scheme-lir "unsupported Core IR in ~a: ~s" (lstate-id st) e)]))

(define (lower-tail-expr st e)
  (cond
    [(sc-tail-app? e)
     (define callee (lower-expr st (sc-tail-app-callee e)))
     (define args (lower-args st (sc-tail-app-args e)))
     (define site (fresh-site! st))
     (end-block! st (sl-tailcall callee args site))]
    [(sc-if? e)
     (define test (lower-expr st (sc-if-test e)))
     (define then-l (fresh-label! st 'tthen))
     (define else-l (fresh-label! st 'telse))
     (end-block! st (sl-branch 'bne test (sl-imm false-value) then-l else-l))
     (start-block! st then-l)
     (lower-tail-expr st (sc-if-then e))
     (start-block! st else-l)
     (lower-tail-expr st (sc-if-alt e))]
    [(sc-begin? e)
     (define xs (sc-begin-exprs e))
     (define n (vector-length xs))
     (cond
       [(zero? n)
        (define v (emit-const-vreg! st unspecified-value))
        (end-block! st (sl-ret v))]
       [else
        (for ([i (in-range (sub1 n))])
          (lower-expr st (vector-ref xs i)))
        (lower-tail-expr st (vector-ref xs (sub1 n)))])]
    [else
     (define v (lower-expr st e))
     (end-block! st (sl-ret v))]))

(define (lower-scheme-lir-function f)
  (unless (sc-core-function? f)
    (error 'lower-scheme-lir "expected sc-core-function, got ~s" f))
  (define id (sc-core-function-id f))
  (define user-nparams (sc-core-function-nparams f))
  (define total-nparams (add1 user-nparams))
  (define arity-flags (sc-core-function-arity-flags f))
  (define min-nparams (sc-core-function-min-nparams f))
  (define pv (make-vector total-nparams #f))
  (for ([i (in-range total-nparams)])
    (vector-set! pv i (sl-vreg i)))
  (define st
    (lstate id total-nparams '() #f '() #f 0 pv 0))
  (start-block! st (sl-entry-label id))
  (for ([i (in-range total-nparams)])
    (emit-instr! st (sl-param (vector-ref pv i) i)))
  (lower-tail-expr st (sc-core-function-body f))
  (when (lstate-cur-open? st)
    (error 'lower-scheme-lir "function ~a did not terminate a block" id))
  (define blocks (list->vector (reverse (lstate-blocks-rev st))))
  (sl-function id total-nparams
               (sc-core-function-free-count f)
               (lstate-nvregs st)
               blocks
               arity-flags
               min-nparams))

(define (lower-scheme-lir-program program)
  (unless (sc-core-program? program)
    (error 'lower-scheme-lir "expected sc-core-program, got ~s" program))
  (define functions
    (for/vector ([f (in-vector (sc-core-program-functions program))])
      (lower-scheme-lir-function f)))
  (define globals
    (for/vector ([g (in-vector (sc-core-program-globals program))])
      (sl-global (sc-core-global-id g))))
  (define modules
    (for/vector ([m (in-vector (sc-core-program-modules program))])
      (sl-module (sc-core-module-path m)
                 (sc-core-module-init-fn m))))
  (sl-program (sc-core-program-entry-global program)
              (sc-core-program-start-fn program)
              functions
              globals
              (vector)
              modules))
