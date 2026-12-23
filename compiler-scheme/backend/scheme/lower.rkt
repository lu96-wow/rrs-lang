#lang racket/base

;; Scheme resolved AST -> scheme Core IR.
;;
;; Responsibilities:
;;   - resolve lexical references to local slots / closure free indices;
;;   - insert explicit heap boxes for assigned+captured lexical bindings
;;     (design/scheme-compiler.md §1.1);
;;   - mark tail-position dynamic applications;
;;   - turn sc-closure free binding ids into references in the *current*
;;     function's environment;
;;   - synthesize module-init functions and the %sc-start wrapper.
;;
;; All closure functions share the uniform convention: hidden closure-self in
;; local slot 0, user parameters in slots 1..nparams.

(provide lower-scheme-program
         lower-scheme-function)

(require racket/list
         racket/vector
         "../../abi/api.rkt"
         (prefix-in ast: "../../lang/scheme/ast.rkt")
         "analysis.rkt"
         "ir.rkt")

(define unspecified-value abi-immediate-unspecified)
(define false-value abi-immediate-false)

;; binding-id -> loc, where loc is one of:
;;   (cons 'local slot)      direct argument/local value slot
;;   (cons 'local-box slot)  slot holds a box pointer (owner of boxed binding)
;;   (cons 'free index)      closure free slot holds captured value
;;   (cons 'free-box index)  closure free slot holds a box pointer
(define (lookup-binding env bid who)
  (define hit (hash-ref env bid #f))
  (unless hit
    (error who "unresolved scheme lexical binding id ~a" bid))
  hit)

(define (loc-storage-ref loc)
  (case (car loc)
    [(local local-box) (sc-local (cdr loc))]
    [(free free-box) (sc-free (cdr loc))]
    [else (error 'lower-scheme-program "bad binding location ~s" loc)]))

(define (loc-boxed? loc)
  (memq (car loc) '(local-box free-box)))

(define (binding-read env bid who)
  (define loc (lookup-binding env bid who))
  (define ref (loc-storage-ref loc))
  (if (loc-boxed? loc)
      (sc-box-ref ref)
      ref))

(define (binding-write env bid value-expr who)
  (define loc (lookup-binding env bid who))
  (define ref (loc-storage-ref loc))
  (case (car loc)
    [(local) (sc-set-local! (cdr loc) value-expr)]
    [(local-box free-box) (sc-box-set! ref value-expr)]
    [(free)
     ;; An assigned captured binding must have been boxed by analysis.
     (error who "internal error: set! of unboxed captured binding id ~a" bid)]
    [else (error who "bad binding location ~s" loc)]))

(define (lower-expr stx env fn-map analysis who tail?)
  (define (expr e) (lower-expr e env fn-map analysis who #f))
  (define (tail-expr e) (lower-expr e env fn-map analysis who tail?))
  (define (expr-list xs)
    (list->vector (for/list ([x (in-vector xs)]) (expr x))))
  (cond
    [(ast:sc-const? stx) (sc-const (ast:sc-const-value stx))]
    [(ast:sc-var? stx) (binding-read env (ast:sc-var-binding-id stx) who)]
    [(ast:sc-global-ref? stx) (sc-global-ref (ast:sc-global-ref-id stx))]
    [(ast:sc-global-set!? stx)
     (sc-global-set! (ast:sc-global-set!-id stx)
                     (expr (ast:sc-global-set!-value stx)))]
    [(ast:sc-if? stx)
     (sc-if (expr (ast:sc-if-test stx))
            (tail-expr (ast:sc-if-then stx))
            (tail-expr (ast:sc-if-alt stx)))]
    [(ast:sc-begin? stx)
     (define xs (ast:sc-begin-exprs stx))
     (define n (vector-length xs))
     (cond
       [(zero? n) (sc-const unspecified-value)]
       [else
        (define lowered
          (for/vector ([x (in-vector xs)] [i (in-naturals)])
            (lower-expr x env fn-map analysis who
                        (and tail? (= i (sub1 n))))))
        (sc-begin lowered)])]
    [(ast:sc-set!? stx)
     (binding-write env
                    (ast:sc-set!-binding-id stx)
                    (expr (ast:sc-set!-value stx))
                    who)]
    [(ast:sc-prim? stx)
     (sc-prim (ast:sc-prim-op stx) (expr-list (ast:sc-prim-args stx)))]
    [(ast:sc-app? stx)
     (define callee (expr (ast:sc-app-callee stx)))
     (define args (expr-list (ast:sc-app-args stx)))
     (if tail?
         (sc-tail-app callee args)
         (sc-app callee args))]
    [(ast:sc-closure? stx)
     (define fn-id (ast:sc-closure-fn-id stx))
     (unless (hash-has-key? fn-map fn-id)
       (error who "closure references unknown function ~a" fn-id))
     ;; The closure node's free-ids vector is in the same order as the target
     ;; sc-function's free-ids, so capture values in that exact order.  For a
     ;; boxed binding the *box pointer* is captured, not the current value.
     (define vals
       (for/vector ([bid (in-vector (ast:sc-closure-free-ids stx))])
         (loc-storage-ref (lookup-binding env bid who))))
     (sc-closure fn-id vals)]
    [else (error who "unsupported scheme AST in lowering: ~s" stx)]))

(define (lower-scheme-function f fn-map analysis)
  (unless (ast:sc-function? f)
    (error 'lower-scheme-program "expected sc-function, got ~s" f))
  (define id (ast:sc-function-id f))
  (define params (ast:sc-function-param-ids f))
  (define frees (ast:sc-function-free-ids f))
  (define nparams (vector-length params))
  (define env (make-hash))
  (define boxing-stmts '())
  ;; local slot 0 is the hidden closure-self parameter
  (for ([bid (in-vector params)] [i (in-naturals)])
    (define slot (add1 i))
    (if (sc-analysis-binding-boxed? analysis bid)
        (begin
          (hash-set! env bid (cons 'local-box slot))
          ;; Allocate the box at function entry and replace the raw argument
          ;; slot with the box pointer.  Header/field init happens before the
          ;; object becomes visible to any safepoint.
          (set! boxing-stmts
                (cons (sc-set-local! slot (sc-box-alloc (sc-local slot)))
                      boxing-stmts)))
        (hash-set! env bid (cons 'local slot))))
  (for ([bid (in-vector frees)] [i (in-naturals)])
    (when (hash-has-key? env bid)
      (error 'lower-scheme-program "binding id ~a is both param and free in ~a"
             bid id))
    (if (sc-analysis-binding-boxed? analysis bid)
        (hash-set! env bid (cons 'free-box i))
        (hash-set! env bid (cons 'free i))))
  (define body (lower-expr (ast:sc-function-body f) env fn-map analysis
                           'lower-scheme-program #t))
  (define full-body
    (if (null? boxing-stmts)
        body
        (sc-begin (vector-append
                   (list->vector (reverse boxing-stmts))
                   (vector body)))))
  (sc-core-function id nparams (vector-length frees) full-body))

(define (module-init-fn-id i)
  (string->symbol (format "sc_init_~a" i)))

(define (lower-module-init m index fn-map analysis)
  (define body-exprs
    (for/list ([item (in-vector (ast:sc-module-items m))])
      (cond
        [(ast:sc-define? item)
         (sc-global-set! (ast:sc-define-id item)
                         (lower-expr (ast:sc-define-expr item) (hash) fn-map
                                     analysis 'lower-scheme-program #f))]
        [else
         (lower-expr item (hash) fn-map analysis
                     'lower-scheme-program #f)])))
  (define id (module-init-fn-id index))
  (define body
    (if (null? body-exprs)
        (sc-const unspecified-value)
        (sc-begin (list->vector body-exprs))))
  (sc-core-function id 0 0 body))

(define (lower-start-fn entry-global init-fn-ids)
  (define init-calls
    (for/list ([id (in-list init-fn-ids)])
      ;; Init functions never touch closure-self; pass #f as a valid value.
      (sc-direct-app id (sc-const false-value) #())))
  ;; The entry call is in tail position of sc_start: main's return goes
  ;; straight back to sc_start's caller (finish) without growing the stack.
  (define entry-call
    (sc-tail-app (sc-global-ref entry-global) #()))
  (define body
    (sc-begin (list->vector (append init-calls (list entry-call)))))
  (sc-core-function 'sc_start 0 0 body))

(define (lower-scheme-program program)
  (unless (ast:sc-program? program)
    (error 'lower-scheme-program "expected sc-program, got ~s" program))
  (define analysis (analyze-scheme-program program))
  (define user-fns (ast:sc-program-functions program))
  (define fn-map
    (for/hash ([f (in-vector user-fns)])
      (values (ast:sc-function-id f) f)))
  (define lowered-user
    (for/vector ([f (in-vector user-fns)])
      (lower-scheme-function f fn-map analysis)))
  (define modules (ast:sc-program-modules program))
  (define init-fns
    (for/vector ([m (in-vector modules)] [i (in-naturals)])
      (lower-module-init m i fn-map analysis)))
  (define core-modules
    (for/vector ([m (in-vector modules)] [i (in-naturals)])
      (sc-core-module (ast:sc-module-path m) (module-init-fn-id i))))
  (define start-fn (lower-start-fn (ast:sc-program-entry program)
                                   (for/list ([f (in-vector init-fns)])
                                     (sc-core-function-id f))))
  (define functions
    (vector-append lowered-user init-fns (vector start-fn)))
  (define globals
    (for/vector ([g (in-vector (ast:sc-program-globals program))])
      (sc-core-global (ast:sc-global-id g))))
  (sc-core-program (ast:sc-program-entry program)
                   'sc_start
                   functions
                   globals
                   core-modules))
