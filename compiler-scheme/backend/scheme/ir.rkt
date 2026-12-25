#lang racket/base

;; Scheme Core IR: binding-resolved, closure-converted, low-level expression
;; tree consumed by the scheme RV64 emitter.
;;
;; Unlike the rt typed AST this IR is dynamically typed: every value is a
;; tagged scheme word.  Lexical addressing is explicit:
;;   - local slot 0 is the function's own closure object (hidden self param)
;;   - local slots 1..nparams are the user parameters
;;   - free index i reads closure slot i at +16 + 8*i
;; No variable is looked up by source symbol after lowering.

(provide
 (struct-out sc-core-program)
 (struct-out sc-core-function)
 (struct-out sc-core-global)
 (struct-out sc-core-module)
 (struct-out sc-const)
 (struct-out sc-core-string-lit)
 (struct-out sc-core-bytes-lit)
 (struct-out sc-core-vector-lit)
 (struct-out sc-local)
 (struct-out sc-free)
 (struct-out sc-global-ref)
 (struct-out sc-global-set!)
 (struct-out sc-set-local!)
 (struct-out sc-box-alloc)
 (struct-out sc-box-ref)
 (struct-out sc-box-set!)
 (struct-out sc-if)
 (struct-out sc-begin)
 (struct-out sc-prim)
 (struct-out sc-app)
 (struct-out sc-tail-app)
 (struct-out sc-closure)
 (struct-out sc-direct-app)
 sc-core-program->datum sc-core-function->datum sc-expr->datum)

(require racket/vector
         "../../../compiler/common/api.rkt")

(struct sc-core-program (entry-global start-fn functions globals modules)
  #:property prop:printable
  (lambda (self) (sc-core-program->datum self)))

;; nparams counts ABI parameter slots excluding hidden self.  Normal functions
;; have arity-flags=0 and exact min-nparams = 1+nparams.  Variadic functions
;; reserve extra-arg/argc/rest slots in nparams (see design/scheme-continuation.md)
;; and carry arity-flags=1 plus the minimum total nparam including self.
(struct sc-core-function (id nparams free-count arity-flags min-nparams body)
  #:property prop:printable
  (lambda (self) (sc-core-function->datum self)))

(struct sc-core-global (id)
  #:property prop:printable
  (lambda (self) (list 'sc-core-global (sc-core-global-id self))))

(struct sc-core-module (path init-fn)
  #:property prop:printable
  (lambda (self) (list 'sc-core-module (module-path->datum (sc-core-module-path self))
                       (sc-core-module-init-fn self))))

(struct sc-const (value))
(struct sc-core-string-lit (value))
(struct sc-core-bytes-lit (value))
(struct sc-core-vector-lit (items))
(struct sc-local (slot))
(struct sc-free (index))
(struct sc-global-ref (id))
(struct sc-global-set! (id value))
(struct sc-set-local! (slot value))
;; Allocate a box with its value field initialized from `init` (no safepoint
;; between header/field initialization and publication).
(struct sc-box-alloc (init))
(struct sc-box-ref (box))
(struct sc-box-set! (box value))
(struct sc-if (test then alt))
(struct sc-begin (exprs))
(struct sc-prim (op args))
(struct sc-app (callee args))
;; Tail-position dynamic call: reuses the current frame (design/scheme-abi §8.3).
(struct sc-tail-app (callee args))
;; free-vals is a vector of sc-local/sc-free refs evaluated in the *current*
;; closure environment and stored into the new closure object.
(struct sc-closure (fn-id free-vals))
;; Internal static call used by synthesized module-init/start wrappers.
(struct sc-direct-app (fn-id self args))

(define (expr-list-datum xs)
  (for/list ([e (in-vector xs)]) (sc-expr->datum e)))

(define (sc-expr->datum e)
  (cond
    [(sc-const? e) (list 'const (sc-const-value e))]
    [(sc-core-string-lit? e) (list 'string-lit (sc-core-string-lit-value e))]
    [(sc-core-bytes-lit? e) (list 'bytes-lit (bytes-length (sc-core-bytes-lit-value e)))]
    [(sc-core-vector-lit? e) (list 'vector-lit (expr-list-datum (sc-core-vector-lit-items e)))]
    [(sc-local? e) (list 'local (sc-local-slot e))]
    [(sc-free? e) (list 'free (sc-free-index e))]
    [(sc-global-ref? e) (list 'global-ref (sc-global-ref-id e))]
    [(sc-global-set!? e) (list 'global-set! (sc-global-set!-id e)
                               (sc-expr->datum (sc-global-set!-value e)))]
    [(sc-set-local!? e) (list 'set-local! (sc-set-local!-slot e)
                              (sc-expr->datum (sc-set-local!-value e)))]
    [(sc-box-alloc? e) (list 'box-alloc (sc-expr->datum (sc-box-alloc-init e)))]
    [(sc-box-ref? e) (list 'box-ref (sc-expr->datum (sc-box-ref-box e)))]
    [(sc-box-set!? e) (list 'box-set! (sc-expr->datum (sc-box-set!-box e))
                            (sc-expr->datum (sc-box-set!-value e)))]
    [(sc-if? e) (list 'if (sc-expr->datum (sc-if-test e))
                      (sc-expr->datum (sc-if-then e))
                      (sc-expr->datum (sc-if-alt e)))]
    [(sc-begin? e) (list 'begin (expr-list-datum (sc-begin-exprs e)))]
    [(sc-prim? e) (list 'prim (sc-prim-op e) (expr-list-datum (sc-prim-args e)))]
    [(sc-app? e) (list 'app (sc-expr->datum (sc-app-callee e))
                       (expr-list-datum (sc-app-args e)))]
    [(sc-tail-app? e) (list 'tail-app (sc-expr->datum (sc-tail-app-callee e))
                            (expr-list-datum (sc-tail-app-args e)))]
    [(sc-closure? e) (list 'closure (sc-closure-fn-id e)
                           (expr-list-datum (sc-closure-free-vals e)))]
    [(sc-direct-app? e) (list 'direct-app (sc-direct-app-fn-id e)
                              (sc-expr->datum (sc-direct-app-self e))
                              (expr-list-datum (sc-direct-app-args e)))]
    [else (printable->datum e)]))

(define (sc-core-function->datum f)
  (list 'sc-core-function
        (sc-core-function-id f)
        (sc-core-function-nparams f)
        (sc-core-function-free-count f)
        (sc-core-function-arity-flags f)
        (sc-core-function-min-nparams f)
        (sc-expr->datum (sc-core-function-body f))))

(define (sc-core-program->datum p)
  (list 'sc-core-program
        (list 'entry-global (sc-core-program-entry-global p))
        (list 'start-fn (sc-core-program-start-fn p))
        (list 'functions
              (for/list ([f (in-vector (sc-core-program-functions p))])
                (sc-core-function->datum f)))
        (list 'globals
              (for/list ([g (in-vector (sc-core-program-globals p))])
                (sc-core-global-id g)))
        (list 'modules
              (for/list ([m (in-vector (sc-core-program-modules p))])
                (printable->datum m)))))
