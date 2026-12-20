#lang racket/base

;; Structured core AST / when-core / flat-env / CPS lowering checks.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../compiler/common/api.rkt"
         "../../compiler/macro/api.rkt"
         "../../frontend/api.rkt"
         "../../compiler/backend/api.rkt")

(define host (hash 'rt-syntax rt-syntax-host-module))

(define (expand-source src [path 'm] #:scope-world [world (make-scope-world)])
  (define forms (read-program-string src))
  (define pe (expand-program forms #:host-modules host
                             #:scope-world world))
  (program-module pe path))

(define (analyze-src src [path 'm])
  (define world (make-scope-world))
  (analyze-rt-module (expand-source src path #:scope-world world)
                     #:scope-world world))

(define (diag-msgs diags) (map diagnostic-msg diags))
(define (find-field d key) (cadr (assq key (cdr d))))
(define (fun-by-name m name)
  (findf (lambda (f) (equal? (typed-fun-name f) name))
         (rt-module-funs m)))
(define (core-fun-by-name m name)
  (findf (lambda (f) (equal? (core-fun-name f) name))
         (core-module-funs m)))
(define (body-last-expr body)
  (if (eq? (ast-tag body) 'block)
      (last (ast-ref body 0))
      body))

(define (find-tag e tag)
  (cond
    [(not (ast? e)) #f]
    [(eq? (ast-tag e) tag) e]
    [else
     (define kids
       (case (ast-tag e)
         [(block) (ast-ref e 0)]
         [(let) (ast-ref e 0)] ; bindings are not ast; body handled below
         [(if) (list (ast-ref e 0) (ast-ref e 1) (ast-ref e 2))]
         [(when while) (list (ast-ref e 0) (ast-ref e 1))]
         [(return) (let ([v (ast-ref e 0)]) (if v (list v) '()))]
         [(set) (list (ast-ref e 1))]
         [(define-var) (let ([i (ast-ref e 2)]) (if i (list i) '()))]
         [(call) (ast-ref e 1)]
         [(call-ptr) (cons (ast-ref e 0) (ast-ref e 1))]
         [(prim make array-of vector-literal) (filter ast? (if (eq? (ast-tag e) 'prim)
                                                               (ast-ref e 1)
                                                               (if (eq? (ast-tag e) 'make)
                                                                   (map cdr (ast-ref e 1))
                                                                   (ast-ref e 1))))]
         [(addr-of read) (list (ast-ref e 0))]
         [else '()]))
     (define hit (ormap (lambda (x) (find-tag x tag)) kids))
     (or hit
         (and (eq? (ast-tag e) 'let)
              (or (ormap (lambda (b) (find-tag (binding-init b) tag))
                         (ast-ref e 0))
                  (find-tag (ast-ref e 1) tag))))]))

;; ---------------------------------------------------------------------------
;; when is a core form (not a macro), with a block body

(define-values (a-when d-when)
  (analyze-src
   "(module m rt
      (define (f (bool b) (s64 x)) s64
        (when b (set! x 1) (set! x 2))
        (return x))
      (provide f))"))
(check-equal? (diag-msgs d-when) '())
(check-equal? (verify-core (find-field a-when 'core-module)) '())

(define typed-when (find-field a-when 'typed-module))
(define f-when (fun-by-name typed-when 'f))
(define when-node
  (findf (lambda (e)
           (and (ast? e)
                (or (eq? (ast-tag e) 'when)
                    (and (eq? (ast-tag e) 'block)
                         (ormap (lambda (x) (and (ast? x) (eq? (ast-tag x) 'when)))
                                (ast-ref e 0))))))
         (list (typed-fun-body f-when))))
(check-not-false when-node)
;; find nested when inside function block
(define when-expr (find-tag (typed-fun-body f-when) 'when))
(check-not-false when-expr)
(check-equal? (ast-type when-expr) 'void)
(check-equal? (ast-tag (ast-ref when-expr 1)) 'block)
(check-equal? (ast-type (ast-ref when-expr 1)) 'void)

;; unless still works as a macro over core when
(define-values (a-unless d-unless)
  (analyze-src
   "(module m rt
      (define (f (bool b) (s64 x)) s64
        (unless b (set! x 3))
        (return x))
      (provide f))"))
(check-equal? (diag-msgs d-unless) '())
(check-equal? (verify-core (find-field a-unless 'core-module)) '())
(check-not-false
 (find-tag (typed-fun-body (fun-by-name (find-field a-unless 'typed-module) 'f))
           'when))

;; ---------------------------------------------------------------------------
;; define-var node type is void, binding type lives in btype

(define-values (a-define d-define)
  (analyze-src
   "(module m rt
      (define (main) void
        (begin
          (set! x 1)
          (define (s64 x) 2)
          (return)))
      (provide main))"))
(check-equal? (diag-msgs d-define) '())
(check-equal? (verify-core (find-field a-define 'core-module)) '())
(define define-body (typed-fun-body (fun-by-name (find-field a-define 'typed-module) 'main)))
(define define-node (find-tag define-body 'define-var))
(check-not-false define-node)
(check-equal? (ast-type define-node) 'void)
(check-equal? (ast-define-var-btype define-node) '(bnum 64 #t))
(check-equal? (ast-tag (ast-define-var-init define-node)) 'literal)

;; ---------------------------------------------------------------------------
;; lambda-ptr-call keeps a call-ptr node with a runtime target expression

(define-values (a-call d-call)
  (analyze-src
   "(module m rt
      (define (callee (s64 x)) s64 (return x))
      (define (main (s64 x)) s64
        (let ((((lambda-ptr callee) fp) (lambda-ptr callee)))
          (return (lambda-ptr-call fp x))))
      (provide callee main))"))
(check-equal? (diag-msgs d-call) '())
(check-equal? (verify-core (find-field a-call 'core-module)) '())
(define typed-call (find-field a-call 'typed-module))
(define main-call (fun-by-name typed-call 'main))
(define call-let (find-tag (typed-fun-body main-call) 'let))
(check-not-false call-let)
(define ret-call (body-last-expr (ast-ref call-let 1)))
(check-equal? (ast-tag ret-call) 'return)
(define call-node (ast-ref ret-call 0))
(check-equal? (ast-tag call-node) 'call-ptr)
(check-equal? (ast-tag (ast-call-target call-node)) 'var)
(check-equal? (ast-type call-node) '(bnum 64 #t))

;; same-signature lambdas are compatible; different signatures are rejected
(define-values (a-fp-ok d-fp-ok)
  (analyze-src
   "(module m rt
      (define (add1 (s64 x)) s64 (return (+ x 1)))
      (define (sub1 (s64 x)) s64 (return (- x 1)))
      (define (main) void
        (let ((((lambda-ptr (s64) s64) fp) (lambda-ptr add1)))
          (set! fp (lambda-ptr sub1))
          (return)))
      (provide add1 sub1 main))"))
(check-equal? (diag-msgs d-fp-ok) '())
(check-equal? (verify-core (find-field a-fp-ok 'core-module)) '())

(define-values (a-fp-bad d-fp-bad)
  (analyze-src
   "(module m rt
      (define (add1 (s64 x)) s64 (return (+ x 1)))
      (define (add2 (s64 x) (s64 y)) s64 (return (+ x y)))
      (define (main) void
        (let ((((lambda-ptr (s64) s64) fp) (lambda-ptr add1)))
          (set! fp (lambda-ptr add2))
          (return)))
      (provide add1 add2 main))"))
(check-true
 (ormap (lambda (m) (regexp-match? #rx"type mismatch" m)) (diag-msgs d-fp-bad)))

;; ---------------------------------------------------------------------------
;; lowering stops a terminated path instead of emitting an unreachable return

(define-values (a-dead d-dead)
  (analyze-src
   "(module m rt
      (define (f) s64
        (begin
          (return 1)
          (return 2)))
      (provide f))"))
(check-equal? (diag-msgs d-dead) '())
(define dead-core (find-field a-dead 'core-module))
(check-equal? (verify-core dead-core) '())
(define dead-f (core-fun-by-name dead-core 'f))
(check-equal? (length (core-fun-blocks dead-f)) 1)
(define dead-term (core-block-term (car (core-fun-blocks dead-f))))
(check-equal? (core-instr-op dead-term) 'ret)
(check-equal? (core-instr-args dead-term) (list (core-i 1)))

;; when body return still keeps the false-path exit block
(define-values (a-wret d-wret)
  (analyze-src
   "(module m rt
      (define (f (bool b)) s64
        (when b (return 1))
        (return 2))
      (provide f))"))
(check-equal? (diag-msgs d-wret) '())
(define wret-core (find-field a-wret 'core-module))
(check-equal? (verify-core wret-core) '())
(define wret-f (core-fun-by-name wret-core 'f))
(check-true (> (length (core-fun-blocks wret-f)) 1))
(check-true
 (ormap (lambda (i) (eq? (core-instr-op i) 'brz))
        (core-fun-instrs wret-f)))

;; ---------------------------------------------------------------------------
;; primitive type/field operands are explicitly wrapped

(define-values (a-prim d-prim)
  (analyze-src
   "(module m rt
      (define (f (b64 p)) b32
        (return (load b32 p 0)))
      (provide f))"))
(check-equal? (diag-msgs d-prim) '())
(check-equal? (verify-core (find-field a-prim 'core-module)) '())
(define prim-body (typed-fun-body (fun-by-name (find-field a-prim 'typed-module) 'f)))
(define prim-return (body-last-expr prim-body))
(check-equal? (ast-tag prim-return) 'return)
(define load-prim (ast-ref prim-return 0))
(check-equal? (ast-tag load-prim) 'prim)
(check-equal? (ast-prim-name load-prim) 'load)
(define load-rands (ast-prim-rands load-prim))
(check-equal? (length load-rands) 3)
(check-true (prim-type? (car load-rands)))
(check-equal? (prim-type-value (car load-rands)) '(bnum 32 #f))
(check-true (ast? (cadr load-rands)))
(check-true (ast? (caddr load-rands)))

(printf "tests/rt/core-forms: ok\n")
