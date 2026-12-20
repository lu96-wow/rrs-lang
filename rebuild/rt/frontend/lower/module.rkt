#lang racket/base

;; Function/module lowering entry points and global initializer handling.

(provide lower-fun
         lower-fun*
         lower-module
         lower-typed-module)

(require racket/list
         "../../compiler/common/diagnostic.rkt"
         "../../compiler/common/sexp.rkt"
         "../../compiler/core/api.rkt"
         "../datum.rkt"
         "../storage.rkt"
         "state.rkt"
         "expr.rkt")

;; ---------------------------------------------------------------------------
;; entry

(define (lower-fun* tf plan decls)
  (define ret (typed-fun-ret tf))
  (define ctx (lctx plan decls (typed-fun-label tf) ret))
  (define st0 (check-plan-vregs plan (initial-state plan decls)))
  (define env (flat-env decls plan))
  (define st1 (lower-params ctx tf st0))
  (define st2 (lower-tail ctx env st1 (typed-fun-body tf) ret))
  (define st3 (finish-state st2))
  (define blocks
    (prune-blocks (reverse (lstate-done-rev st3)) (list 'block 0)))
  (define raw-fun
    (make-core-fun (typed-fun-label tf)
                   (typed-fun-name tf)
                   (core-params tf plan)
                   (project-type ret decls)
                   (reverse (lstate-vregs-rev st3))
                   (reverse (lstate-slots-rev st3))
                   (list 'block 0)
                   blocks
                   (typed-fun-src tf)))
  (define fun (prune-vregs raw-fun))
  (values fun
          (reverse (lstate-consts-rev st3))
          (reverse (lstate-diags-rev st3))))

(define (lower-fun tf plan decls)
  (define-values (fun _consts diags) (lower-fun* tf plan decls))
  (values fun diags))

(define (translate-global-init init)
  (cond
    [(not init) #f]
    [(and (pair? init) (memq (car init) '(i g c))) init]
    [(and (ast? init) (eq? (ast-tag init) 'literal))
     (define d (ast-ref init 0))
     (cond
       [(boolean? d) (core-i (if d 1 0))]
       [(integer? d) (core-i d)]
       [(and (pair? d) (eq? (car d) 'char)) (core-i (cadr d))]
       [(and (pair? d) (or (eq? (car d) 'string) (eq? (car d) 'bytes)))
        (list 'bytes (cdr d))]
       [(and (pair? d) (eq? (car d) 'layout-ref)) (core-i 0)]
       [else #f])]
    [(and (pair? init) (eq? (car init) 'bytes)) init]
    [else #f]))

(define (core-globals-from-decls decls)
  (for/list ([g (in-list (rt-declarations-globals decls))])
    (make-core-global (global-decl-label g)
                      (project-type (global-decl-type g) decls)
                      #f)))

(define (core-globals-from-defs globals decls)
  (for/list ([g (in-list globals)])
    (make-core-global (rt-global-label g)
                      (project-type (rt-global-type g) decls)
                      (translate-global-init (rt-global-init g)))))

(define (append-global-diags globals diags)
  (append
   diags
   (for/list ([g (in-list globals)]
              #:when (and (rt-global-init g)
                          (not (translate-global-init (rt-global-init g)))
                          (not (ast? (rt-global-init g)))))
     (make-diagnostic 'rt-lower "global initializer is not a constant"
                      (rt-global-init g)
                      #:srcloc (and (ast? (rt-global-init g))
                                    (src->srcloc (ast-src (rt-global-init g))))))))

;; Convenience for a single-module slice.
(define (lower-module path tf plan decls)
  (define-values (fun consts diags) (lower-fun* tf plan decls))
  (define globals
    (append consts (core-globals-from-decls decls)))
  (values (make-core-module path globals (list fun))
          (append-global-diags '() diags)))

;; Full typed-module lowering used by the rebuilt rt frontend.
(define (resolve-entry-fun decls entry-function)
  (and entry-function
       (entry-function? entry-function)
       (findf (lambda (fd)
                (equal? (fun-decl-key fd) (entry-function-key entry-function)))
              (rt-declarations-funs decls))))

;; Any global whose typed AST initializer is not statically encodable belongs
;; in the synthetic #%image-init function.  This includes aggregates and
;; scalar/lambda-ptr globals with non-literal initializer expressions.
(define (lower-image-init-fun gls)
  (define src #f)
  (for/list ([g (in-list gls)]
             #:when (let ([init (rt-global-init g)])
                      (and init
                           (ast? init)
                           (not (translate-global-init init)))))
    (ast-set src 'void
             (place-var src (rt-global-type g) (rt-global-key g))
             (rt-global-init g))))

(define (lower-typed-module typed-module decls plan-module
                            #:entry-function [entry-function #f]
                            #:image-init? [image-init? #t])
  (define entries (storage-plan-module-entries plan-module))
  (define plan-by-label (make-hash))
  (for ([e (in-list entries)])
    (hash-set! plan-by-label (car e) (cadr e)))
  (define-values (funs consts diags)
    (for/fold ([fs '()] [cs '()] [ds '()])
              ([tf (in-list (rt-module-funs typed-module))])
      (define p (hash-ref plan-by-label (typed-fun-label tf) #f))
      (cond
        [(not p)
         (values fs cs
                 (append ds (list (make-diagnostic
                                   'rt-lower
                                   "missing storage-plan for function"
                                   (typed-fun-label tf)
                                   #:srcloc (src->srcloc (typed-fun-src tf))))))]
        [else
         (define-values (cf cg cd) (lower-fun* tf p decls))
         (values (append fs (list cf))
                 (append cs cg)
                 (append ds cd))])))
  (define gls (rt-module-globals typed-module))
  (define-values (funs* init-consts diags*)
    (if (not image-init?)
        (values funs '() diags)
        (let ([fd (resolve-entry-fun decls entry-function)])
          (cond
            [(not fd)
             ;; No entry to wrap (e.g. library-only module); no image-init.
             (values funs '() diags)]
            [(not (null? (fun-decl-param-types fd)))
             (values funs '()
                     (append diags
                             (list (make-diagnostic
                                    'rt-lower
                                    "#%image-init entry function must take no parameters"
                                    (fun-decl-label fd)))))]
            [else
             (define init-sets (lower-image-init-fun gls))
             (define entry-call
               (ast-call #f (fun-decl-ret fd) (fun-decl-label fd) '()))
             (define body
               (ast-begin #f 'void (append init-sets (list entry-call))))
             (define init-tf
               (make-typed-fun '#%image-init "#%image-init" '() 'void body #f))
             (define init-plan (plan-typed-fun init-tf))
             (define-values (init-core init-consts init-diags)
               (lower-fun* init-tf init-plan decls))
             (values (append funs (list init-core))
                     init-consts
                     (append diags init-diags))]))))
  (define globals
    (append consts init-consts (core-globals-from-defs gls decls)))
  (values (make-core-module (rt-module-path typed-module)
                            globals funs*)
          (append-global-diags gls diags*)))
