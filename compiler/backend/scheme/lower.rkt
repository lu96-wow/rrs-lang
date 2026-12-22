#lang racket/base

;; Scheme resolved AST -> scheme Core IR.
;;
;; Responsibilities:
;;   - resolve lexical references to local slots / closure free indices;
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
         "ir.rkt")

(define unspecified-value abi-immediate-unspecified)
(define false-value abi-immediate-false)

;; binding-id -> (cons 'local slot) | (cons 'free index)
(define (lookup-binding env bid who)
  (define hit (hash-ref env bid #f))
  (unless hit
    (error who "unresolved scheme lexical binding id ~a" bid))
  hit)

(define (binding-ref env bid who)
  (define loc (lookup-binding env bid who))
  (case (car loc)
    [(local) (sc-local (cdr loc))]
    [(free) (sc-free (cdr loc))]
    [else (error who "bad binding location ~s" loc)]))

(define (lower-expr stx env fn-map who)
  (define (expr e) (lower-expr e env fn-map who))
  (define (expr-list xs)
    (list->vector (for/list ([x (in-vector xs)]) (expr x))))
  (cond
    [(ast:sc-const? stx) (sc-const (ast:sc-const-value stx))]
    [(ast:sc-var? stx) (binding-ref env (ast:sc-var-binding-id stx) who)]
    [(ast:sc-global-ref? stx) (sc-global-ref (ast:sc-global-ref-id stx))]
    [(ast:sc-global-set!? stx)
     (sc-global-set! (ast:sc-global-set!-id stx)
                     (expr (ast:sc-global-set!-value stx)))]
    [(ast:sc-if? stx)
     (sc-if (expr (ast:sc-if-test stx))
            (expr (ast:sc-if-then stx))
            (expr (ast:sc-if-alt stx)))]
    [(ast:sc-begin? stx)
     (sc-begin (expr-list (ast:sc-begin-exprs stx)))]
    [(ast:sc-set!? stx)
     (define loc (lookup-binding env (ast:sc-set!-binding-id stx) who))
     (unless (eq? (car loc) 'local)
       (error who "set! of captured/free scheme binding is not supported yet"))
     (sc-set-local! (cdr loc) (expr (ast:sc-set!-value stx)))]
    [(ast:sc-prim? stx)
     (sc-prim (ast:sc-prim-op stx) (expr-list (ast:sc-prim-args stx)))]
    [(ast:sc-app? stx)
     (sc-app (expr (ast:sc-app-callee stx))
             (expr-list (ast:sc-app-args stx)))]
    [(ast:sc-closure? stx)
     (define fn-id (ast:sc-closure-fn-id stx))
     (unless (hash-has-key? fn-map fn-id)
       (error who "closure references unknown function ~a" fn-id))
     ;; The closure node's free-ids vector is in the same order as the target
     ;; sc-function's free-ids, so capture values in that exact order.
     (define vals
       (for/vector ([bid (in-vector (ast:sc-closure-free-ids stx))])
         (binding-ref env bid who)))
     (sc-closure fn-id vals)]
    [else (error who "unsupported scheme AST in lowering: ~s" stx)]))

(define (lower-scheme-function f fn-map)
  (unless (ast:sc-function? f)
    (error 'lower-scheme-program "expected sc-function, got ~s" f))
  (define id (ast:sc-function-id f))
  (define params (ast:sc-function-param-ids f))
  (define frees (ast:sc-function-free-ids f))
  (define nparams (vector-length params))
  (define env (make-hash))
  ;; local slot 0 is the hidden closure-self parameter
  (for ([bid (in-vector params)] [i (in-naturals)])
    (hash-set! env bid (cons 'local (add1 i))))
  (for ([bid (in-vector frees)] [i (in-naturals)])
    (when (hash-has-key? env bid)
      (error 'lower-scheme-program "binding id ~a is both param and free in ~a"
             bid id))
    (hash-set! env bid (cons 'free i)))
  (define body (lower-expr (ast:sc-function-body f) env fn-map
                           'lower-scheme-program))
  (sc-core-function id nparams (vector-length frees) body))

(define (module-init-fn-id i)
  (string->symbol (format "sc_init_~a" i)))

(define (lower-module-init m index fn-map)
  (define body-exprs
    (for/list ([item (in-vector (ast:sc-module-items m))])
      (cond
        [(ast:sc-define? item)
         (sc-global-set! (ast:sc-define-id item)
                         (lower-expr (ast:sc-define-expr item) (hash) fn-map
                                     'lower-scheme-program))]
        [else
         (lower-expr item (hash) fn-map 'lower-scheme-program)])))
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
  (define entry-call
    (sc-app (sc-global-ref entry-global) #()))
  (define body
    (sc-begin (list->vector (append init-calls (list entry-call)))))
  (sc-core-function 'sc_start 0 0 body))

(define (lower-scheme-program program)
  (unless (ast:sc-program? program)
    (error 'lower-scheme-program "expected sc-program, got ~s" program))
  (define user-fns (ast:sc-program-functions program))
  (define fn-map
    (for/hash ([f (in-vector user-fns)])
      (values (ast:sc-function-id f) f)))
  (define lowered-user
    (for/vector ([f (in-vector user-fns)])
      (lower-scheme-function f fn-map)))
  (define modules (ast:sc-program-modules program))
  (define init-fns
    (for/vector ([m (in-vector modules)] [i (in-naturals)])
      (lower-module-init m i fn-map)))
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
