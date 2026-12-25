#lang racket/base

;; Scheme Core-front mutation/capture analysis (design/scheme-compiler.md §1.1).
;;
;; Binding ids are unique integers assigned by the parser to lifted-function
;; parameters (macro-expanded let binds become lambda parameters).  A lexical
;; binding needs a heap box iff it is both assigned (sc-set!) and captured
;; (appears in the free-ids of some function other than its owner).

(provide (struct-out sc-analysis)
         analyze-scheme-program
         sc-analysis-binding-assigned?
         sc-analysis-binding-captured?
         sc-analysis-binding-boxed?
         sc-analysis-owner-of)

(require racket/vector
         "../../lang/scheme/ast.rkt")

(struct sc-analysis (assigned captured boxed owner)
  #:transparent)

(define (make-id-set) (make-hasheq))
(define (id-set-add! s id) (hash-set! s id #t))
(define (id-set-member? s id) (and (hash-ref s id #f) #t))

(define (walk-expr e assigned)
  (cond
    [(or (sc-const? e) (sc-string-lit? e) (sc-bytes-lit? e)) (void)]
    [(sc-vector-lit? e)
     (for ([x (in-vector (sc-vector-lit-items e))])
       (walk-expr x assigned))]
    [(sc-var? e) (void)]
    [(sc-global-ref? e) (void)]
    [(sc-closure? e) (void)]
    [(sc-global-set!? e)
     (walk-expr (sc-global-set!-value e) assigned)]
    [(sc-set!? e)
     (id-set-add! assigned (sc-set!-binding-id e))
     (walk-expr (sc-set!-value e) assigned)]
    [(sc-if? e)
     (walk-expr (sc-if-test e) assigned)
     (walk-expr (sc-if-then e) assigned)
     (walk-expr (sc-if-alt e) assigned)]
    [(sc-begin? e)
     (for ([x (in-vector (sc-begin-exprs e))])
       (walk-expr x assigned))]
    [(sc-prim? e)
     (for ([x (in-vector (sc-prim-args e))])
       (walk-expr x assigned))]
    [(sc-app? e)
     (walk-expr (sc-app-callee e) assigned)
     (for ([x (in-vector (sc-app-args e))])
       (walk-expr x assigned))]
    [else
     (error 'analyze-scheme-program "unsupported scheme AST: ~s" e)]))

(define (analyze-scheme-program program)
  (unless (sc-program? program)
    (error 'analyze-scheme-program "expected sc-program, got ~s" program))
  (define fns (sc-program-functions program))
  (define assigned (make-id-set))
  (define owner (make-hasheq))
  (for ([f (in-vector fns)])
    (define fid (sc-function-id f))
    (for ([bid (in-vector (sc-function-param-ids f))])
      (when (hash-has-key? owner bid)
        (error 'analyze-scheme-program
               "binding id ~a owned by multiple functions" bid))
      (hash-set! owner bid fid))
    (define rest-bid (sc-function-rest-id f))
    (when rest-bid
      (when (hash-has-key? owner rest-bid)
        (error 'analyze-scheme-program
               "binding id ~a owned by multiple functions" rest-bid))
      (hash-set! owner rest-bid fid))
    (walk-expr (sc-function-body f) assigned))
  (define captured (make-id-set))
  (for ([f (in-vector fns)])
    (define fid (sc-function-id f))
    (for ([bid (in-vector (sc-function-free-ids f))])
      (define own (hash-ref owner bid #f))
      (when (and own (not (eq? own fid)))
        (id-set-add! captured bid))))
  (define boxed (make-id-set))
  (for ([bid (in-hash-keys assigned)])
    (when (id-set-member? captured bid)
      (id-set-add! boxed bid)))
  (sc-analysis assigned captured boxed owner))

(define (sc-analysis-binding-assigned? a bid)
  (id-set-member? (sc-analysis-assigned a) bid))
(define (sc-analysis-binding-captured? a bid)
  (id-set-member? (sc-analysis-captured a) bid))
(define (sc-analysis-binding-boxed? a bid)
  (id-set-member? (sc-analysis-boxed a) bid))
(define (sc-analysis-owner-of a bid)
  (hash-ref (sc-analysis-owner a) bid #f))
