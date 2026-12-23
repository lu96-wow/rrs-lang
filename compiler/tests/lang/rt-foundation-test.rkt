#lang racket/base

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/vector
         "../../common/api.rkt"
         "../../common/diagnostics.rkt"
         "../../lang/rt/types.rkt"
         "../../lang/rt/declarations.rkt"
         "../../lang/rt/raw-ast.rkt"
         "../../lang/rt/ast.rkt"
         "../../lang/rt/diagnostic.rkt")

;; ---------------------------------------------------------------------------
;; IDs and labels

(define p1 (datum->module-path '(a b)))
(define p2 (datum->module-path '(/ a b)))
(define bf (binding-id p1 'runtime 'f))
(define bf2 (binding-id p1 'runtime 'f))
(define bg (binding-id p1 'runtime 'g))
(check-true (binding-id=? bf bf2))
(check-false (binding-id=? bf bg))
(check-false (binding-id=? bf (binding-id p2 'runtime 'f)))
(check-equal? (label-function bf) "rt_fn_rel_a_b__runtime__f")
(check-equal? (label-global bf) "rt_global_rel_a_b__runtime__f")
(check-equal? (label-module-init p1) "rt_module_init_rel_a_b")
(check-equal? (label-call-desc 'f1) "rt_call_desc_f1")

;; ---------------------------------------------------------------------------
;; primitive/compound types and layout

(check-true (rt-type? 'b8))
(check-true (rt-type? (ptr-type 'b64)))
(check-true (rt-type? (array-type 's16 4)))
(check-false (rt-type? 'val))
(check-equal? (rt-int-width 'b64) 64)
(check-true (int-literal-fits? 's8 -128))
(check-true (int-literal-fits? 's8 127))
(check-false (int-literal-fits? 's8 128))
(check-true (int-literal-fits? 'b8 255))
(check-false (int-literal-fits? 'b8 -1))
(check-equal? (rt-normalize-int 'b8 257) 1)
(check-equal? (rt-normalize-int 's8 255) -1)

(define tid (type-id (binding-id p1 'runtime 'S)))
(define st (struct-type tid))
(check-true (rt-type? st))
(check-true (rt-type=? st (struct-type tid)))
(check-false (rt-type=? st (struct-type (type-id (binding-id p1 'runtime 'T)))))
(check-true (rt-type=? (lambda-ptr-type (vector 'b64 'b64) 'b64)
                       (lambda-ptr-type (vector 'b64 'b64) 'b64)))
(check-false (rt-type=? (lambda-ptr-type (vector 'b64) 'b64)
                        (lambda-ptr-type (vector 's64) 'b64)))

(define-values (s8 a8) (type-size-align 'b8 #f))
(check-equal? (list s8 a8) '(1 1))
(define-values (ss as) (type-size-align st (lambda (id)
                                             (if (equal? id tid)
                                                 (cons 24 8)
                                                 #f))))
(check-equal? (list ss as) '(24 8))
(define arr (array-type st 3))
(define-values (asize aalign) (type-size-align arr (lambda (id) (cons 24 8))))
(check-equal? (list asize aalign) '(72 8))

;; natural layout: b8 @0, b64 @8, s16 @16 => end 18, align 8 => size 24
(define-values (nsize nalign noffs)
  (compute-natural-layout (vector 'b8 'b64 's16) #f))
(check-equal? nsize 24)
(check-equal? nalign 8)
(check-equal? (vector->list noffs) '(0 8 16))

;; empty struct
(define-values (esize ealign eoffs)
  (compute-natural-layout (vector) #f))
(check-equal? (list esize ealign (vector->list eoffs)) '(0 1 ()))

;; explicit layout validation
(check-equal? (validate-explicit-layout 24 8 (vector 'b8 'b64 's16) (vector 0 8 16) #f)
              '())
(check-true (pair? (validate-explicit-layout 24 8 (vector 'b8 'b64 's16)
                                             (vector 1 4 16) #f)))
(check-true (pair? (validate-explicit-layout 16 8 (vector 'b8 'b64 's16)
                                             (vector 0 8 16) #f)))
(check-true (pair? (validate-explicit-layout 24 4 (vector 'b8 'b64 's16)
                                             (vector 0 8 16) #f)))
(check-true (pair? (validate-explicit-layout 24 8 (vector 'b64 'b64)
                                             (vector 0 4) #f)))
(check-true (pair? (validate-explicit-layout 24 3 (vector 'b8) (vector 0) #f)))

;; ---------------------------------------------------------------------------
;; integer literal unification / branch join

(define tc (make-tc-state))
(define i1 (fresh-ivar! tc))
(define i2 (fresh-ivar! tc))
(define u (unify-int! tc i1 i2 '+ #f))
(check-true (ivar? u))
(void (ensure-compat! tc u 's16 'binding #f))
(check-equal? (deref tc i1) 's16)
(check-equal? (finalize-type tc i2) 's16)

(define tc2 (make-tc-state))
(define free-i (fresh-ivar! tc2))
(check-equal? (finalize-type tc2 free-i) 's64)

(define tc3 (make-tc-state))
(check-equal? (join-branch-types! tc3 'never 'b32 #f) 'b32)
(check-equal? (join-branch-types! tc3 'never 'never #f) 'never)
(check-exn exn:fail?
           (lambda () (join-branch-types! tc3 'void 'b32 #f)))
(check-exn exn:fail?
           (lambda () (ensure-compat! tc3 'b64 's64 'test #f)))

;; ---------------------------------------------------------------------------
;; raw/typed AST shapes and field-name preservation

(define loc (srcloc '<test> 0 1))
(define r-int (raw-int 42 loc))
(define r-var (raw-var 0 'x loc))
(define r-field-place (raw-place-field (raw-place-var 0 's loc) 'f loc))
(define r-read (raw-read r-field-place loc))
(check-true (raw-place? r-field-place))
(check-true (raw-operand? (raw-expr-operand r-read)))
(check-true (raw-field-operand? (raw-field-operand (struct-type tid) 'f)))
(check-equal? (raw-expr->datum r-int) '(int 42))
(check-equal? (raw-expr->datum r-var) '(var 0 x))
(check-equal? (raw-expr->datum r-read)
              '(read (place-field (place-var 0 s) f)))

(define t-field-place (rt-place-field (rt-place-var 0 's st loc)
                                      (field-id tid 'f) 'f 'b64 loc))
(check-true (rt-place? t-field-place))

;; ---------------------------------------------------------------------------
;; pass diagnostic boundary returns (values #f diags)

(define-values (out diags)
  (run-rt-pass (lambda () (parse-error 'rt-parse "boom" (stx 'x)))))
(check-false out)
(check-equal? (length diags) 1)
(check-equal? (diagnostic-msg (car diags)) "boom")

(printf "tests/lang/rt-foundation: ok\n")
