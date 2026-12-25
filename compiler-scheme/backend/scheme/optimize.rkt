#lang racket/base

;; Small deterministic scheme LIR optimizer (S2, design/scheme-compiler.md §2.6).
;;
;; Rules kept local and low-risk:
;;   1. tagged fixnum constant folding for arithmetic/comparison primitives
;;      (overflow / non-fixnum trap cases are never folded);
;;   2. same-block const/mov propagation (cleared at call/alloc/trap/memory
;;      barriers) + self-mov elimination;
;;   3. constant branch folding + unreachable block pruning;
;;   4. simple closure-alloc -> direct-call devirtualization;
;;   5. dead pure def elimination (only pure instructions are removable).

(provide optimize-scheme-program
         optimize-scheme-function)

(require racket/list
         racket/vector
         "../../abi/api.rkt"
         "lir.rkt"
         "analyzer.rkt"
         "liveness.rkt")

(define mask64 #xFFFFFFFFFFFFFFFF)
(define (u64 n) (bitwise-and n mask64))
(define (s64 n)
  (define u (u64 n))
  (if (>= u #x8000000000000000) (- u #x10000000000000000) u))

;; ---------------------------------------------------------------------------
;; operand rewriting

(define (resolve-operand o aliases)
  (let loop ([x o] [fuel 32])
    (cond
      [(zero? fuel) x]
      [(sl-vreg? x)
       (define hit (hash-ref aliases (sl-vreg-id x) #f))
       (if hit (loop hit (sub1 fuel)) x)]
      [else x])))

;; Rewrite only *source* operands through the resolver; destination operands
;; are definitions and must never be substituted by an alias.
(define (rewrite-uses inst r)
  (define (r* o) (and o (r o)))
  (define (rv v) (for/vector ([a (in-vector v)]) (r a)))
  (cond
    [(sl-param? inst) inst]
    [(sl-const? inst) inst]
    [(sl-mov? inst)
     (sl-mov (sl-mov-dst inst) (r (sl-mov-src inst)))]
    [(sl-local-load? inst) inst]
    [(sl-local-store? inst)
     (sl-local-store (sl-local-store-index inst) (r (sl-local-store-src inst)))]
    [(sl-free-load? inst)
     (sl-free-load (sl-free-load-dst inst)
                   (r (sl-free-load-self inst))
                   (sl-free-load-index inst))]
    [(sl-free-store? inst)
     (sl-free-store (r (sl-free-store-self inst))
                    (sl-free-store-index inst)
                    (r (sl-free-store-src inst)))]
    [(sl-box-alloc? inst)
     (sl-box-alloc (sl-box-alloc-dst inst)
                   (r (sl-box-alloc-init inst))
                   (sl-box-alloc-site inst))]
    [(sl-box-ref? inst)
     (sl-box-ref (sl-box-ref-dst inst) (r (sl-box-ref-box inst)))]
    [(sl-box-set!? inst)
     (sl-box-set! (r (sl-box-set!-box inst)) (r (sl-box-set!-src inst)))]
    [(sl-obj-alloc? inst) inst]
    [(sl-alloc-dyn? inst)
     (sl-alloc-dyn (sl-alloc-dyn-dst inst)
                   (sl-alloc-dyn-type inst)
                   (r (sl-alloc-dyn-len inst))
                   (r (sl-alloc-dyn-fill inst))
                   (sl-alloc-dyn-site inst))]
    [(sl-load? inst)
     (sl-load (sl-load-type inst)
              (sl-load-dst inst)
              (r (sl-load-addr inst))
              (sl-load-offset inst))]
    [(sl-store? inst)
     (sl-store (sl-store-type inst)
               (r (sl-store-value inst))
               (r (sl-store-addr inst))
               (sl-store-offset inst))]
    [(sl-global-load? inst) inst]
    [(sl-global-store? inst)
     (sl-global-store (sl-global-store-gid inst)
                      (r (sl-global-store-src inst)))]
    [(sl-prim? inst)
     (sl-prim (sl-prim-op inst) (sl-prim-dst inst) (rv (sl-prim-args inst)))]
    [(sl-closure-alloc? inst)
     (sl-closure-alloc (sl-closure-alloc-dst inst)
                       (sl-closure-alloc-fn-id inst)
                       (rv (sl-closure-alloc-free-vals inst))
                       (sl-closure-alloc-site inst))]
    [(sl-call? inst)
     (sl-call (sl-call-dst inst)
              (r (sl-call-callee inst))
              (rv (sl-call-args inst))
              (sl-call-site inst))]
    [(sl-call-direct? inst)
     (sl-call-direct (sl-call-direct-dst inst)
                     (sl-call-direct-fn-id inst)
                     (rv (sl-call-direct-args inst))
                     (sl-call-direct-site inst))]
    [(sl-call-with-prompt? inst)
     (sl-call-with-prompt (sl-call-with-prompt-dst inst)
                          (r (sl-call-with-prompt-proc inst))
                          (r (sl-call-with-prompt-prompt inst))
                          (sl-call-with-prompt-site inst))]
    [(sl-capture? inst) inst]
    [(sl-capture-delimited? inst)
     (sl-capture-delimited (sl-capture-delimited-dst inst)
                           (r (sl-capture-delimited-tag inst))
                           (sl-capture-delimited-site inst))]
    [(sl-resume? inst)
     (sl-resume (r (sl-resume-cont inst)) (r (sl-resume-value inst)))]
    [(sl-marks-bundle? inst)
     (sl-marks-bundle (sl-marks-bundle-dst inst)
                      (r (sl-marks-bundle-tag inst))
                      (sl-marks-bundle-site inst))]
    [else (error 'scheme-optimize "not a scheme LIR instruction: ~s" inst)]))

;; ---------------------------------------------------------------------------
;; constant folding

(define (bool-imm b) (sl-imm (if b abi-immediate-true abi-immediate-false)))

(define (fold-prim op args)
  (define n (vector-length args))
  (define (arg-imm i)
    (define a (vector-ref args i))
    (and (sl-imm? a) (sl-imm-value a)))
  (cond
    [(memq op '(+ - * = < <= > >=))
     (and (= n 2)
          (let ([a (arg-imm 0)] [b (arg-imm 1)])
            (and a b
                 (scheme-fixnum? a) (scheme-fixnum? b)
                 (let ([va (scheme-fixnum-value a)]
                       [vb (scheme-fixnum-value b)])
                   (case op
                     [(+ - *)
                      (define r (case op [(+) (+ va vb)] [(-) (- va vb)] [(*) (* va vb)]))
                      (and (>= r abi-fixnum-least)
                           (<= r abi-fixnum-greatest)
                           (sl-imm (scheme-make-fixnum r)))]
                     [(=) (bool-imm (= va vb))]
                     [(<) (bool-imm (< va vb))]
                     [(<=) (bool-imm (<= va vb))]
                     [(>) (bool-imm (> va vb))]
                     [(>=) (bool-imm (>= va vb))])))))]
    [(eq? op 'eq?)
     (and (= n 2)
          (let ([a (arg-imm 0)] [b (arg-imm 1)])
            (and a b (bool-imm (= (u64 a) (u64 b))))))]
    [(eq? op 'not)
     (and (= n 1)
          (let ([a (arg-imm 0)])
            (and a (bool-imm (not (= a abi-immediate-false))))))]
    [(eq? op 'null?)
     (and (= n 1)
          (let ([a (arg-imm 0)])
            (and a (bool-imm (= a abi-immediate-null)))))]
    [(eq? op 'pair?)
     (and (= n 1)
          (let ([a (arg-imm 0)])
            (and a
                 (not (= (bitwise-and a abi-tag-mask) abi-tag-heap-pointer))
                 (bool-imm #f))))]
    [else #f]))

(define (eval-branch op a b)
  (define ua (u64 a)) (define ub (u64 b))
  (case op
    [(beq) (= ua ub)]
    [(bne) (not (= ua ub))]
    [(bltu) (< ua ub)]
    [(bgeu) (>= ua ub)]
    [(blt) (< (s64 a) (s64 b))]
    [(bge) (>= (s64 a) (s64 b))]
    [(ble) (<= (s64 a) (s64 b))]
    [(bgt) (> (s64 a) (s64 b))]
    [else (error 'scheme-optimize "unknown branch op ~a" op)]))

;; ---------------------------------------------------------------------------
;; per-block propagation / folding / devirt

(define (invalidate-aliases aliases defs)
  (if (null? defs)
      aliases
      (let ([def-mask (bitset-from-ids defs)])
        (for/hash ([(k v) (in-hash aliases)]
                   #:unless (or (bitset-member? def-mask k)
                                (and (sl-vreg? v)
                                     (bitset-member? def-mask (sl-vreg-id v)))))
          (values k v)))))

(define (invalidate-known known defs)
  (for/hash ([(k v) (in-hash known)]
             #:unless (memv k defs))
    (values k v)))

(define (fold-block-instrs instrs fn-nparams)
  (define out '())
  (define aliases (hash))
  (define known (hash))
  (define (emit! inst)
    (set! out (cons inst out)))
  (for ([inst0 (in-vector instrs)])
    ;; Resolve operands from current aliases.
    (define inst1 (rewrite-uses inst0
                                (lambda (o) (resolve-operand o aliases))))
    ;; Devirtualize a direct call to a known closure-alloc target.
    (define inst2
      (cond
        [(sl-call? inst1)
         (define callee (sl-call-callee inst1))
         (define fn-target
           (and (sl-vreg? callee)
                (hash-ref known (sl-vreg-id callee) #f)))
         (define args (sl-call-args inst1))
         ;; Only devirtualize when static arity matches; a mismatched dynamic
         ;; call must reach the runtime arity trap (exit code 13), not turn
         ;; into a compile-time emitter error.
         (define arity-ok?
           (and fn-target
                fn-nparams
                (= (hash-ref fn-nparams fn-target -1)
                   (add1 (vector-length args)))))
         (if arity-ok?
             (let* ([full (vector-append (vector callee) args)])
               (sl-call-direct (sl-call-dst inst1) fn-target full
                               (sl-call-site inst1)))
             inst1)]
        [else inst1]))
    ;; Fold primitives / simplify movs.
    (define inst3
      (cond
        [(sl-prim? inst2)
         (define folded (fold-prim (sl-prim-op inst2) (sl-prim-args inst2)))
         (if folded
             (sl-const (sl-prim-dst inst2) (sl-imm-value folded))
             inst2)]
        [(sl-mov? inst2)
         (define dst (sl-mov-dst inst2))
         (define src (sl-mov-src inst2))
         (cond
           [(and (sl-vreg? dst) (sl-vreg? src)
                 (= (sl-vreg-id dst) (sl-vreg-id src)))
            #f]
           [(sl-imm? src)
            (sl-const dst (sl-imm-value src))]
           [else inst2])]
        [else inst2]))
    (cond
      [(not inst3)
       ;; self-mov removed
       (void)]
      [else
       (define info (analyze-sl-instr inst3))
       (define defs (sl-info-defs info))
       (set! aliases (invalidate-aliases aliases defs))
       (set! known (invalidate-known known defs))
       ;; Update const/mov aliases before barrier clearing.
       (cond
         [(sl-const? inst3)
          (when (sl-vreg? (sl-const-dst inst3))
            (set! aliases (hash-set aliases (sl-vreg-id (sl-const-dst inst3))
                                    (sl-imm (sl-const-value inst3)))))]
         [(sl-mov? inst3)
          (when (sl-vreg? (sl-mov-dst inst3))
            (set! aliases (hash-set aliases (sl-vreg-id (sl-mov-dst inst3))
                                    (sl-mov-src inst3))))]
         [(sl-closure-alloc? inst3)
          (when (sl-vreg? (sl-closure-alloc-dst inst3))
            (set! known (hash-set known (sl-vreg-id (sl-closure-alloc-dst inst3))
                                  (sl-closure-alloc-fn-id inst3))))])
       ;; Barrier clears copy/const aliases (docs: no propagation across
       ;; call/alloc/asm/trap boundary).
       (when (sl-info-barrier? info)
         (set! aliases (hash)))
       (emit! inst3)]))
  (values (list->vector (reverse out)) aliases known))

(define (fold-block-term term aliases known fn-nparams)
  (cond
    [(sl-branch? term)
     (define a (resolve-operand (sl-branch-a term) aliases))
     (define b (resolve-operand (sl-branch-b term) aliases))
     (cond
       [(and (sl-imm? a) (sl-imm? b))
        (define taken (eval-branch (sl-branch-op term)
                                   (sl-imm-value a) (sl-imm-value b)))
        (sl-jump (if taken
                     (sl-branch-true-label term)
                     (sl-branch-false-label term)))]
       [else
        (sl-branch (sl-branch-op term) a b
                   (sl-branch-true-label term)
                   (sl-branch-false-label term))])]
    [(sl-tailcall? term)
     (define callee (resolve-operand (sl-tailcall-callee term) aliases))
     (define args (for/vector ([a (in-vector (sl-tailcall-args term))])
                    (resolve-operand a aliases)))
     (define fn-target
       (and (sl-vreg? callee)
            (hash-ref known (sl-vreg-id callee) #f)))
     (define arity-ok?
       (and fn-target
            fn-nparams
            (= (hash-ref fn-nparams fn-target -1)
               (add1 (vector-length args)))))
     (if arity-ok?
         (sl-tailcall-direct fn-target
                             (vector-append (vector callee) args)
                             (sl-tailcall-site term))
         (sl-tailcall callee args (sl-tailcall-site term)))]
    [(sl-tailcall-direct? term)
     (sl-tailcall-direct (sl-tailcall-direct-fn-id term)
                         (for/vector ([a (in-vector (sl-tailcall-direct-args term))])
                           (resolve-operand a aliases))
                         (sl-tailcall-direct-site term))]
    [(sl-ret? term)
     (define v (sl-ret-value term))
     (sl-ret (and v (resolve-operand v aliases)))]
    [else term]))

;; ---------------------------------------------------------------------------
;; CFG pruning

(define (prune-unreachable fn)
  (define blocks (sl-function-blocks fn))
  (define n (vector-length blocks))
  (define by-label (make-hash))
  (for ([b (in-vector blocks)]) (hash-set! by-label (sl-block-label b) b))
  (define visited (make-hash))
  (define (dfs label)
    (unless (hash-has-key? visited label)
      (hash-set! visited label #t)
      (define b (hash-ref by-label label #f))
      (when b
        (for ([s (in-list (sl-term-succ-labels (sl-block-term b)))])
          (dfs s)))))
  (when (positive? n)
    (dfs (sl-block-label (vector-ref blocks 0))))
  (define kept
    (for/vector ([b (in-vector blocks)]
                 #:when (hash-has-key? visited (sl-block-label b)))
      b))
  (if (= (vector-length kept) n)
      (values fn #f)
      (values (sl-function (sl-function-id fn)
                           (sl-function-nparams fn)
                           (sl-function-free-count fn)
                           (sl-function-nvregs fn)
                           kept
                           (sl-function-arity-flags fn)
                           (sl-function-min-nparams fn))
              #t)))

;; ---------------------------------------------------------------------------
;; dead pure def elimination

(define (dead-pure-pass fn)
  (define liveness (analyze-liveness fn))
  (define blocks (sl-function-blocks fn))
  (define changed? #f)
  (define new-blocks
    (for/vector ([b (in-vector blocks)] [bi (in-naturals)])
      (define instrs (sl-block-instrs b))
      (define m (vector-length instrs))
      (define kept '())
      (for ([inst (in-vector instrs)] [ii (in-naturals)])
        (define info (analyze-sl-item inst))
        (define defs (sl-info-defs info))
        (define live-out (liveness-item-live-out liveness bi ii))
        (define dead?
          (and (sl-info-pure? info)
               (pair? defs)
               (for/and ([d (in-list defs)])
                 (not (bitset-member? live-out d)))))
        (if dead?
            (set! changed? #t)
            (set! kept (cons inst kept))))
      (sl-block (sl-block-label b)
                (list->vector (reverse kept))
                (sl-block-term b))))
  (values
   (sl-function (sl-function-id fn)
                (sl-function-nparams fn)
                (sl-function-free-count fn)
                (sl-function-nvregs fn)
                new-blocks
                (sl-function-arity-flags fn)
                (sl-function-min-nparams fn))
   changed?))

;; ---------------------------------------------------------------------------
;; public entry points

(define (optimize-scheme-function fn [fn-nparams #f])
  (unless (sl-function? fn)
    (error 'scheme-optimize "expected sl-function, got ~s" fn))
  (define id (sl-function-id fn))
  ;; pass 1: per-block rewrite + folding + devirt
  (define rewritten-blocks
    (for/vector ([b (in-vector (sl-function-blocks fn))])
      (define-values (instrs end-aliases end-known)
        (fold-block-instrs (sl-block-instrs b) fn-nparams))
      (define term1 (fold-block-term (sl-block-term b) end-aliases end-known fn-nparams))
      (sl-block (sl-block-label b) instrs term1)))
  (define fn1 (sl-function id
                           (sl-function-nparams fn)
                           (sl-function-free-count fn)
                           (sl-function-nvregs fn)
                           rewritten-blocks
                           (sl-function-arity-flags fn)
                           (sl-function-min-nparams fn)))
  ;; pass 2: prune unreachable blocks
  (define-values (fn2 _pruned?) (prune-unreachable fn1))
  ;; pass 3: dead pure defs until fixpoint
  (let loop ([cur fn2] [fuel 16])
    (cond
      [(zero? fuel) cur]
      [else
       (define-values (next changed?) (dead-pure-pass cur))
       (if changed? (loop next (sub1 fuel)) next)])))

(define (optimize-scheme-program program)
  (unless (sl-program? program)
    (error 'scheme-optimize "expected sl-program, got ~s" program))
  ;; Devirtualization is only valid for exact-arity targets; variadic
  ;; closures keep their dynamic call so the runtime arity checks apply.
  (define fn-nparams
    (for/hash ([f (in-vector (sl-program-functions program))])
      (values (sl-function-id f)
              (if (= (sl-function-arity-flags f)
                     abi-code-desc-arity-variadic)
                  -1
                  (sl-function-nparams f)))))
  (sl-program (sl-program-entry-global program)
              (sl-program-start-fn program)
              (for/vector ([f (in-vector (sl-program-functions program))])
                (optimize-scheme-function f fn-nparams))
              (sl-program-globals program)
              (sl-program-constants program)
              (sl-program-modules program)))
