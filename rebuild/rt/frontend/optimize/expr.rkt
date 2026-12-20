#lang racket/base

;; Typed-AST optimization traversal and immutable let constant propagation.

(provide optimize-expr)

(require racket/list
         "../../compiler/common/api.rkt"
         "../datum.rkt"
         "const-fun.rkt"
         "fold.rkt")

;; ---------------------------------------------------------------------------
;; constant propagation (only immutable let-bound scalar literals)

(define (literal-const e)
  (and (ast? e)
       (eq? (ast-tag e) 'literal)
       (constant-datum? (ast-ref e 0))
       e))

(define (place-root-var-keys p)
  (cond
    [(eq? (place-tag p) 'var) (list (place-ref p 0))]
    [(place-base-place p) (place-root-var-keys (place-base-place p))]
    [else '()]))

;; Keys that may be changed through mutation/aliasing are never propagated.
(define (collect-unsafe-keys e)
  (define seen (make-hash))
  (define (add! k) (hash-set! seen k #t))
  (define (walk-place p)
    (when (place? p)
      (when (place-base-place p) (walk-place (place-base-place p)))
      (for ([x (in-list (place-child-exprs p))]) (walk x))))
  (define (walk x)
    (when (ast? x)
      (case (ast-tag x)
        [(asm)
         ;; out/inout bindings write back to their rt variables; those keys
         ;; must not be propagated as immutable constants.
         (define bfield (ast-ref x 0))
         (for ([b (in-list (cadr bfield))])
           (define mode (and (pair? b) (cadr b)))
           (define key (and (pair? b) (caddr b)))
           (when (and key (memq mode '(out inout))) (add! key)))]
        [(set addr-of)
         (for ([k (in-list (place-root-var-keys (ast-ref x 0)))]) (add! k))]
        [else (void)])
      (for ([p (in-list (ast-child-places x))])
        (walk-place p))
      (for ([c (in-list (ast-child-exprs x))])
        (walk c))))
  (walk e)
  (hash-keys seen))

;; ---------------------------------------------------------------------------
;; expression traversal

(define (optimize-place p structs env unsafe const-funs)
  (define src (place-src p))
  (define type (place-type p))
  (case (place-tag p)
    [(var) p]
    [(field)
     (place-field src type
                  (optimize-place (place-ref p 0) structs env unsafe const-funs)
                  (place-ref p 1))]
    [(index)
     (place-index src type
                  (optimize-place (place-ref p 0) structs env unsafe const-funs)
                  (optimize-expr (place-ref p 1) structs env unsafe const-funs))]
    [(deref)
     (place-deref src type
                  (optimize-expr (place-ref p 0) structs env unsafe const-funs)
                  (place-deref-explicit p))]
    [else (error 'rt-optimize "unknown place tag: ~a" (place-tag p))]))

(define (optimize-ast-expr e structs env unsafe const-funs)
  (define unsafe* (or unsafe (collect-unsafe-keys e)))
  (define src (ast-src e))
  (define type (ast-type e))
  (case (ast-tag e)
    [(literal lambda-ptr asm) e]
    [(var)
     (define key (ast-ref e 0))
     (define hit (assoc key env))
     (if hit
         (ast-literal src type (cdr hit))
         e)]
    [(define-var)
     (define init (ast-ref e 2))
     (ast-define-var src (ast-ref e 0) (ast-ref e 1)
                     (and init
                          (optimize-expr init structs env unsafe* const-funs)))]
    [(set)
     (ast-set src type
              (optimize-place (ast-ref e 0) structs env unsafe* const-funs)
              (optimize-expr (ast-ref e 1) structs env unsafe* const-funs))]
    [(if)
     (ast-if src type
             (optimize-expr (ast-ref e 0) structs env unsafe* const-funs)
             (optimize-expr (ast-ref e 1) structs env unsafe* const-funs)
             (optimize-expr (ast-ref e 2) structs env unsafe* const-funs))]
    [(when)
     (ast-when src type
               (optimize-expr (ast-ref e 0) structs env unsafe* const-funs)
               (optimize-expr (ast-ref e 1) structs env unsafe* const-funs))]
    [(while)
     (ast-while src type
                (optimize-expr (ast-ref e 0) structs env unsafe* const-funs)
                (optimize-expr (ast-ref e 1) structs env unsafe* const-funs))]
    [(return)
     (define v (ast-ref e 0))
     (ast-return src type
                 (and v
                      (optimize-expr v structs env unsafe* const-funs)))]
    [(block)
     (ast-block src type
                (for/list ([x (in-list (ast-ref e 0))])
                  (optimize-expr x structs env unsafe* const-funs)))]
    [(let)
     (define-values (bs-rev env*)
       (for/fold ([bs-rev '()] [env env])
                 ([b (in-list (ast-ref e 0))])
         (define init* (optimize-expr (binding-init b) structs env unsafe* const-funs))
         (define b* (make-let-binding (binding-key b) (binding-type b)
                                      init* (binding-src b)))
         (define key (binding-key b))
         (define lit (literal-const init*))
         (define env**
           (if (and lit (not (member key unsafe*)))
               (cons (cons key (ast-ref lit 0)) env)
               env))
         (values (cons b* bs-rev) env**)))
     (ast-let src type (reverse bs-rev)
              (optimize-expr (ast-ref e 1) structs env* unsafe* const-funs))]
    [(call)
     (define label (ast-ref e 0))
     (define rands
       (for/list ([x (in-list (ast-ref e 1))])
         (optimize-expr x structs env unsafe* const-funs)))
     (or (fold-constant-call e rands const-funs)
         (ast-call src type label rands))]
    [(call-ptr)
     (ast-call-ptr src type
                   (optimize-expr (ast-ref e 0) structs env unsafe* const-funs)
                   (for/list ([x (in-list (ast-ref e 1))])
                     (optimize-expr x structs env unsafe* const-funs)))]
    [(prim)
     (define rands
       (for/list ([r (in-list (ast-ref e 1))])
         (if (ast? r)
             (optimize-expr r structs env unsafe* const-funs)
             r)))
     (define e* (ast-prim src type (ast-ref e 0) rands))
     (or (fold-prim e* structs) e*)]
    [(addr-of)
     (ast-addr-of src type
                  (optimize-place (ast-ref e 0) structs env unsafe* const-funs))]
    [(read)
     (ast-read src type
               (optimize-place (ast-ref e 0) structs env unsafe* const-funs))]
    [(make)
     (ast-make src type (ast-ref e 0)
               (for/list ([p (in-list (ast-ref e 1))])
                 (cons (car p)
                       (optimize-expr (cdr p) structs env unsafe* const-funs))))]
    [(zero) e]
    [(array-of)
     (ast-array-of src type (ast-ref e 0)
                   (for/list ([x (in-list (ast-ref e 1))])
                     (optimize-expr x structs env unsafe* const-funs)))]
    [(vector-literal)
     (ast-vector-literal src type (ast-ref e 0)
                         (for/list ([x (in-list (ast-ref e 1))])
                           (optimize-expr x structs env unsafe* const-funs)))]
    [else (error 'rt-optimize "unknown ast tag: ~a" (ast-tag e))]))

(define (optimize-expr e [structs '()] [env '()] [unsafe #f] [const-funs #f])
  (if (ast? e)
      (optimize-ast-expr e structs env unsafe const-funs)
      e))
