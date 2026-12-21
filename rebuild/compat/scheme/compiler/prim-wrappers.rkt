#lang racket/base

;; Compile-time first-class primitive wrappers.
;;
;; A primitive referenced in value position is lowered to a hidden module
;; global holding a normal Scheme closure.  The wrapper closure is synthesized
;; as raw scheme AST during parse and compiled by the ordinary closure/case
;; lowering pipeline:
;;   - exact arity: one fixed lambda;
;;   - finite arity range: a case-lambda with one fixed clause per arity;
;;   - unbounded variability: a rest-formals lambda plus an optional hidden
;;     recursive helper closure for folds / comparison chains / apply packing.
;; The hidden globals are initialized by the module initializer before user
;; globals, so any function/global initializer can reference the primitive.

(provide collect-prim-ref-names
         synthesize-prim-value-globals)

(require racket/list
         "../../rt/compiler/common/api.rkt"
         "datum.rkt"
         "names.rkt")

(define (lit src d) (make-s-lit src d))
(define (loc src key) (make-s-local src key))
(define (gref src label) (make-s-global src label))
(define (prim-call src name args) (make-s-prim src name args))
(define (if* src test then else) (make-s-if src test then else))
(define (app* src rator args) (make-s-app src rator args))
(define (trap-expr src)
  ;; `(car #f)` faults on the runtime type check.
  (prim-call src 'car (list (lit src #f))))

;; ---------------------------------------------------------------------------
;; collection

(define (collect-prim-ref-names mod)
  (define seen (make-hash))
  (define names-rev '())
  (define (add! name)
    (unless (hash-has-key? seen name)
      (hash-set! seen name #t)
      (set! names-rev (cons name names-rev))))
  (define (walk x)
    (cond
      [(s-prim-ref? x) (add! (s-prim-ref-name x))]
      [(s-lit? x) (void)]
      [(s-const? x) (void)]
      [(s-local? x) (void)]
      [(s-global? x) (void)]
      [(s-fun-ref? x) (void)]
      [(s-if? x)
       (walk (s-if-test x)) (walk (s-if-then x)) (walk (s-if-else x))]
      [(s-begin? x)
       (for ([e (in-list (s-begin-exprs x))]) (walk e))]
      [(s-record-new? x)
       (for ([e (in-list (s-record-new-fields x))]) (walk e))]
      [(s-record-pred? x) (walk (s-record-pred-arg x))]
      [(s-record-ref? x) (walk (s-record-ref-arg x))]
      [(s-set-local? x) (walk (s-set-local-rhs x))]
      [(s-set-global? x) (walk (s-set-global-rhs x))]
      [(s-call? x)
       (for ([e (in-list (s-call-args x))]) (walk e))]
      [(s-prim? x)
       (for ([e (in-list (s-prim-args x))]) (walk e))]
      [(s-boundary? x)
       (for ([e (in-list (s-boundary-args x))]) (walk e))]
      [(s-lambda? x) (walk (s-lambda-body x))]
      [(s-case-lambda? x)
       (for ([cl (in-list (s-case-lambda-clauses x))]) (walk (s-lambda-body cl)))]
      [(s-app? x)
       (walk (s-app-rator x))
       (for ([e (in-list (s-app-args x))]) (walk e))]
      [else (void)]))
  (for ([f (in-list (scheme-module-funs mod))]) (walk (scheme-fun-body f)))
  (for ([g (in-list (scheme-module-globals mod))]) (walk (scheme-global-init g)))
  (reverse names-rev))

;; ---------------------------------------------------------------------------
;; AST helpers

(define (fresh-formals fresh src names)
  (define pairs
    (for/list ([n (in-list names)])
      (define k (fresh n))
      (list k n)))
  (values (for/list ([p (in-list pairs)])
            (make-scheme-formal (car p) (cadr p)))
          (for/list ([p (in-list pairs)])
            (define k (car p))
            (loc src k))))

(define (fixed-lambda fresh src formal-names body-builder)
  (define-values (formals locals) (fresh-formals fresh src formal-names))
  (make-s-lambda src formals #f (body-builder locals)))

(define (rest-lambda fresh src required-names rest-name body-builder)
  (define-values (req-formals req-locals)
    (fresh-formals fresh src required-names))
  (define rest-key (fresh rest-name))
  (define rest-formal (make-scheme-formal rest-key rest-name))
  (define rest-local (loc src rest-key))
  (make-s-lambda src req-formals rest-formal
                 (body-builder req-locals rest-local)))

(define (name-list prefix n)
  (for/list ([i (in-range n)])
    (string->symbol (format "~a~a" prefix i))))

(define (prim-lambda fresh src name arity)
  ;; fresh-formals takes local name symbols; build fresh per clause.
  (define keys
    (for/list ([i (in-range arity)])
      (fresh (string->symbol (format "p~a" i)))))
  (define formals
    (for/list ([k (in-list keys)] [i (in-range arity)])
      (make-scheme-formal k (string->symbol (format "p~a" i)))))
  (define locals (for/list ([k (in-list keys)]) (loc src k)))
  (make-s-lambda src formals #f (prim-call src name locals)))

;; ---------------------------------------------------------------------------
;; globals

(define (make-global label init src)
  (make-scheme-global label
                      (let ([s (symbol->string (if (symbol? (car (reverse label)))
                                                   (car (reverse label))
                                                   'prim))])
                        (string->symbol (format "%prim-~a" s)))
                      init
                      src))

(define (fold-spec name)
  (case name
    [(+) (list 0 0 '+)]
    [(*) (list 0 1 '*)]
    [(fx+) (list 0 0 'fx+)]
    [(fx*) (list 0 1 'fx*)]
    [(fxand) (list 0 -1 'fxand)]
    [(fxior) (list 0 0 'fxior)]
    [(fxxor) (list 0 0 'fxxor)]
    [(-) (list 1 #f '-)]
    [(fx-) (list 1 #f 'fx-)]
    [(min) (list 1 #f 'min)]
    [(max) (list 1 #f 'max)]
    [(fxmin) (list 1 #f 'fxmin)]
    [(fxmax) (list 1 #f 'fxmax)]
    [else #f]))

(define (compare-chain? name)
  (and (memq name '(= < > <= >= fx= fx< fx> fx<= fx>=)) #t))

(define (unbounded-hash-ctor name)
  (case name
    [(hash) 'make-immutable-hash]
    [(hasheq) 'make-immutable-hasheq]
    [(hasheqv) 'make-immutable-hasheqv]
    [else #f]))

(define (make-fold-globals path src name min identity bin fresh)
  (define value-label (scheme-prim-value-label path name))
  (define helper-label (scheme-prim-helper-label path name))
  ;; helper (acc rest) -> left fold
  (define helper-lam
    (fixed-lambda
     fresh src '(acc rest)
     (lambda (locals)
       (define acc* (car locals))
       (define rest* (cadr locals))
       (if* src
            (prim-call src 'null? (list rest*))
            acc*
            (app* src (gref src helper-label)
                  (list (prim-call src bin
                                   (list acc* (prim-call src 'car (list rest*))))
                        (prim-call src 'cdr (list rest*))))))))
  (define helper-global (make-global helper-label helper-lam src))
  ;; wrapper
  (define wrapper-lam
    (cond
      [(zero? min)
       (rest-lambda
        fresh src '() 'args
        (lambda (_req args)
          (if* src
               (prim-call src 'null? (list args))
               (lit src identity)
               (if* src
                    (prim-call src 'null? (list (prim-call src 'cdr (list args))))
                    (prim-call src 'car (list args))
                    (app* src (gref src helper-label)
                          (list (prim-call src 'car (list args))
                                (prim-call src 'cdr (list args))))))))]
      [else
       (rest-lambda
        fresh src '(first) 'rest
        (lambda (req rest*)
          (define first* (car req))
          (if* src
               (prim-call src 'null? (list rest*))
               (if (eq? name '-)
                   (prim-call src '- (list first*))
                   (if (eq? name 'fx-)
                       (prim-call src 'fx- (list first*))
                       first*))
               (app* src (gref src helper-label)
                     (list first* rest*)))))]))
  (list helper-global (make-global value-label wrapper-lam src)))

(define (make-compare-globals path src name fresh)
  (define value-label (scheme-prim-value-label path name))
  (define helper-label (scheme-prim-helper-label path name))
  (define helper-lam
    (fixed-lambda
     fresh src '(prev rest)
     (lambda (locals)
       (define prev* (car locals))
       (define rest* (cadr locals))
       (if* src
            (prim-call src 'null? (list rest*))
            (lit src #t)
            (if* src
                 (prim-call src name
                            (list prev* (prim-call src 'car (list rest*))))
                 (app* src (gref src helper-label)
                       (list (prim-call src 'car (list rest*))
                             (prim-call src 'cdr (list rest*))))
                 (lit src #f))))))
  (define helper-global (make-global helper-label helper-lam src))
  ;; comparison primitives have min arity 2 and unbounded extra args.
  (define wrapper-lam
    (rest-lambda
     fresh src '(a b) 'rest
     (lambda (req rest*)
       (define a* (car req))
       (define b* (cadr req))
       (app* src (gref src helper-label)
             (list a* (prim-call src 'cons (list b* rest*)))))))
  (list helper-global (make-global value-label wrapper-lam src)))

(define (make-hash-globals path src name fresh)
  (define value-label (scheme-prim-value-label path name))
  (define helper-label (scheme-prim-helper-label path name))
  (define ctor (unbounded-hash-ctor name))
  (define helper-lam
    (fixed-lambda
     fresh src '(args)
     (lambda (locals)
       (define args* (car locals))
       (if* src
            (prim-call src 'null? (list args*))
            (lit src '())
            (if* src
                 (prim-call src 'null?
                            (list (prim-call src 'cdr (list args*))))
                 (trap-expr src)
                 (prim-call src 'cons
                            (list
                             (prim-call src 'cons
                                        (list (prim-call src 'car (list args*))
                                              (prim-call src 'car
                                                         (list (prim-call src 'cdr
                                                                          (list args*))))))
                             (app* src (gref src helper-label)
                                   (list (prim-call src 'cdr
                                                    (list (prim-call src 'cdr
                                                                     (list args*)))))))))))))
  (define helper-global (make-global helper-label helper-lam src))
  (define wrapper-lam
    (rest-lambda
     fresh src '() 'args
     (lambda (_req args)
       (prim-call src ctor
                  (list (app* src (gref src helper-label) (list args)))))))
  (list helper-global (make-global value-label wrapper-lam src)))

(define (make-apply-globals path src fresh)
  (define name 'apply)
  (define value-label (scheme-prim-value-label path name))
  (define helper-label (scheme-prim-helper-label path name))
  ;; helper (first rest) builds the combined argument list:
  ;; first is the next leading arg or the final list when rest is empty.
  (define helper-lam
    (fixed-lambda
     fresh src '(first rest)
     (lambda (locals)
       (define first* (car locals))
       (define rest* (cadr locals))
       (if* src
            (prim-call src 'null? (list rest*))
            first*
            (prim-call src 'cons
                       (list first*
                             (app* src (gref src helper-label)
                                   (list (prim-call src 'car (list rest*))
                                         (prim-call src 'cdr (list rest*))))))))))
  (define helper-global (make-global helper-label helper-lam src))
  (define wrapper-lam
    (rest-lambda
     fresh src '(rator first) 'rest
     (lambda (req rest*)
       (define rator* (car req))
       (define first* (cadr req))
       (define combined (app* src (gref src helper-label)
                              (list first* rest*)))
       (prim-call src 'apply (list rator* combined)))))
  (list helper-global (make-global value-label wrapper-lam src)))

(define (make-void-globals path src fresh)
  (define value-label (scheme-prim-value-label path 'void))
  (define wrapper-lam
    (rest-lambda
     fresh src '() 'args
     (lambda (_req _args)
       (prim-call src 'void '()))))
  (list (make-global value-label wrapper-lam src)))

(define (make-unbounded-globals path src name fresh)
  (cond
    [(fold-spec name)
     (define spec (fold-spec name))
     (make-fold-globals path src name (car spec) (cadr spec)
                        (caddr spec) fresh)]
    [(compare-chain? name) (make-compare-globals path src name fresh)]
    [(unbounded-hash-ctor name) (make-hash-globals path src name fresh)]
    [(eq? name 'apply) (make-apply-globals path src fresh)]
    [(eq? name 'void) (make-void-globals path src fresh)]
    [else
     (error 'prim-wrappers "no unbounded wrapper rule for primitive ~a" name)]))

(define (make-prim-globals path src name fresh)
  (define spec (scheme-primitive-arity-spec name))
  (cond
    [(not spec)
     (error 'prim-wrappers "not a primitive: ~a" name)]
    [(exact-integer? spec)
     (list (make-global (scheme-prim-value-label path name)
                        (prim-lambda fresh src name spec)
                        src))]
    [(and (list? spec) (cadr spec))
     ;; finite range -> case-lambda with exact arity clauses
     (define min-arity (car spec))
     (define max-arity (cadr spec))
     (define even-only? (and (>= (length spec) 3) (eq? (caddr spec) 'even)))
     (define arities
       (for/list ([k (in-range min-arity (add1 max-arity))]
                  #:when (or (not even-only?) (even? k)))
         k))
     (define clauses
       (for/list ([k (in-list arities)])
         (prim-lambda fresh src name k)))
     (list (make-global (scheme-prim-value-label path name)
                        (make-s-case-lambda src clauses)
                        src))]
    [else
     (make-unbounded-globals path src name fresh)]))

(define (synthesize-prim-value-globals path names fresh-key [src #f])
  (append*
   (for/list ([name (in-list names)])
     (make-prim-globals path src name fresh-key))))
