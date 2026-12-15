#lang racket/base

;; Variadic primitive operators: (+ a b c), n-ary bitwise/boolean fold,
;; chained comparisons, arity/type diagnostics, and binary core lowering.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../common/api.rkt"
         "../../macro/api.rkt"
         "../../lang/rt/api.rkt"
         "../../core/api.rkt")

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

(define (diag-msgs diags)
  (map diagnostic-msg diags))

(define (find-field d key)
  (cadr (assq key (cdr d))))

(define (type-source-name t)
  (cond
    [(equal? t '(bnum 64 #t)) "s64"]
    [(equal? t '(bnum 32 #t)) "s32"]
    [(eq? t 'bool) "bool"]
    [else (error 'type-source-name "unsupported test type ~s" t)]))

(define (const-fun-src expr type)
  (format "
(module m rt
  (define-fun (f ()) ~a
    (return ~a))
  (provide f))" (type-source-name type) expr))

(define (last-body-expr body)
  (if (eq? (ast-tag body) 'block)
      (last (ast-ref body 0))
      body))

(define (folded-value expr type)
  (define-values (a d) (analyze-src (const-fun-src expr type)))
  (check-equal? (diag-msgs d) '())
  (define typed (find-field a 'typed-module))
  (define body (typed-fun-body (car (rt-module-funs typed))))
  (define ret (last-body-expr body))
  (check-equal? (ast-tag ret) 'return)
  (define lit (ast-ref ret 0))
  (check-true (ast? lit))
  (check-equal? (ast-tag lit) 'literal)
  (check-equal? (ast-type lit) type)
  (ast-ref lit 0))

;; ---------------------------------------------------------------------------
;; constant folding: variadic arithmetic / bitwise / boolean

(define s64 '(bnum 64 #t))
(define s32 '(bnum 32 #t))

(check-equal? (folded-value "(+ 1 2 3)" s64) 6)
(check-equal? (folded-value "(- 10 3 2)" s64) 5)
(check-equal? (folded-value "(* 2 3 4)" s64) 24)
(check-equal? (folded-value "(/ 20 2 2)" s64) 5)
(check-equal? (folded-value "(rem 17 5 2)" s64) 0)
(check-equal? (folded-value "(+ 1 2 3 4 5)" s64) 15)
(check-equal? (folded-value "(band 7 3 1)" s64) 1)
(check-equal? (folded-value "(bor 1 2 4)" s64) 7)
(check-equal? (folded-value "(bxor 1 3 1)" s64) 3)
(check-equal? (folded-value "(land #t #t #t)" 'bool) #t)
(check-equal? (folded-value "(land #t #t #f)" 'bool) #f)
(check-equal? (folded-value "(lor #f #f #t)" 'bool) #t)
(check-equal? (folded-value "(lor #f #f #f)" 'bool) #f)

;; narrow results normalize after each fold step (s32 wraparound first)
(check-equal? (folded-value "(+ 2147483647 1 0)" s32) -2147483648)

;; ---------------------------------------------------------------------------
;; constant folding: chained comparisons / equality

(check-equal? (folded-value "(= 2 2 2)" 'bool) #t)
(check-equal? (folded-value "(= 2 2 3)" 'bool) #f)
(check-equal? (folded-value "(< 1 2 3)" 'bool) #t)
(check-equal? (folded-value "(< 1 3 2)" 'bool) #f)
(check-equal? (folded-value "(<= 1 1 2)" 'bool) #t)
(check-equal? (folded-value "(> 3 2 1)" 'bool) #t)
(check-equal? (folded-value "(>= 3 3 2)" 'bool) #t)

;; ---------------------------------------------------------------------------
;; type errors name the offending operand

(define-values (a-bad d-bad)
  (analyze-src
   "(module m rt
      (define-fun (f ((s32 a) (s64 b))) s64
        (return (+ a b 1)))
      (provide f))"))
(check-false a-bad)
(check-true
 (ormap (lambda (s) (regexp-match? #rx"operand 2" s))
        (diag-msgs d-bad)))

;; ---------------------------------------------------------------------------
;; arity diagnostics

(define (arity-fails? expr rx [type "s64"])
  (define-values (a d) (analyze-src
                        (format "
(module m rt
  (define-fun (f ()) ~a
    (return ~a))
  (provide f))" type expr)))
  (and (not a)
       (ormap (lambda (s) (regexp-match? rx s)) (diag-msgs d))
       #t))

(check-true (arity-fails? "(+)" #rx"at least 2"))
(check-true (arity-fails? "(+ 1)" #rx"at least 2"))
(check-false (arity-fails? "(+ 1 2)" #rx""))
(check-true (arity-fails? "(!= 1 2 3)" #rx"expects 2"))
(check-true (arity-fails? "(shl 1 2 3)" #rx"expects 2"))
(check-false (arity-fails? "(land #t #t)" #rx"" "bool"))

;; ---------------------------------------------------------------------------
;; non-constant variadic lowering: fold to binary core ops

(define-values (a-ir d-ir)
  (analyze-src
   "(module m rt
      (define-fun (sum3 ((s64 a) (s64 b) (s64 c))) s64
        (return (+ a b c)))
      (define-fun (lt3 ((s64 a) (s64 b) (s64 c))) bool
        (return (< a b c)))
      (provide sum3 lt3))"))
(check-equal? (diag-msgs d-ir) '())
(define ir-core (find-field a-ir 'core-module))
(check-equal? (verify-core ir-core) '())

(define (core-fun-by-name m name)
  (findf (lambda (f) (equal? (core-fun-name f) name))
         (core-module-funs m)))

(define sum3 (core-fun-by-name ir-core 'sum3))
(define sum3-ops
  (for/list ([i (in-list (core-fun-instrs sum3))])
    (core-instr-op i)))
(check-equal? (count (lambda (op) (eq? op 'binop)) sum3-ops)
              2)
(define add-ops
  (for/list ([i (in-list (core-fun-instrs sum3))]
             #:when (eq? (core-instr-op i) 'binop)
             #:when (eq? (car (core-instr-args i)) 'add))
    i))
(check-equal? (length add-ops) 2)

(define lt3 (core-fun-by-name ir-core 'lt3))
(define lt3-cmps
  (for/list ([i (in-list (core-fun-instrs lt3))]
             #:when (eq? (core-instr-op i) 'cmp)
             #:when (eq? (car (core-instr-args i)) 'lt))
    i))
(check-equal? (length lt3-cmps) 2)
(check-true
 (ormap (lambda (i)
          (and (eq? (core-instr-op i) 'binop)
               (eq? (car (core-instr-args i)) 'and)))
        (core-fun-instrs lt3)))

;; typed AST keeps the n-ary prim node (three operands)
(define typed-ir (find-field a-ir 'typed-module))
(define typed-sum3 (findf (lambda (f) (equal? (typed-fun-name f) 'sum3))
                          (rt-module-funs typed-ir)))
(define typed-ret (last-body-expr (typed-fun-body typed-sum3)))
(check-equal? (ast-tag typed-ret) 'return)
(define typed-prim (ast-ref typed-ret 0))
(check-equal? (ast-tag typed-prim) 'prim)
(check-equal? (length (ast-ref typed-prim 1)) 3)

;; backend accepts the lowered module
(define backend-result (run-module-backend ir-core))
(check-equal? (cadr (assq 'diagnostics (cdr backend-result))) '())

(printf "tests/rt/variadic-prim: ok\n")
