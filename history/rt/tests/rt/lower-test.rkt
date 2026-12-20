#lang racket/base

;; rt lower tests: hand-written typed AST + storage-plan -> core IR.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../compiler/backend/api.rkt"
         "../../frontend/datum.rkt"
         "../../frontend/lower.rkt")

(define b32 '(bnum 32 #t))
(define bool 'bool)
(define void 'void)

(define (lit t n) (ast-literal #f t n))
(define (varref t k) (ast-var #f t k))
(define (ret t v) (ast-return #f t v))
(define (begin-e t es) (ast-begin #f t es))
(define (prim-e t name rands) (ast-prim #f t name rands))
(define (call-e t callee rands) (ast-call #f t callee rands))

(define empty-plan (make-storage-plan '() '() '() '()))
(define empty-decls (make-rt-declarations 'm '() '()))

(define (check-lowered fun diags [decls empty-decls])
  (check-equal? diags '())
  (check-equal? (verify-core (make-core-module 'm '() (list fun))) '())
  (define cfg (build-cfg fun))
  (define live (liveness fun cfg))
  (check-equal? (verify-live-info fun cfg live) '())
  (values))

;; ---------------------------------------------------------------------------
;; constant main

(define const-fun
  (make-typed-fun 'main "main" '() b32
                  (ret b32 (lit b32 42))
                  #f))
(define-values (const-core const-diags)
  (lower-fun const-fun empty-plan empty-decls))
(check-lowered const-core const-diags)
(check-equal? (core-fun-vregs const-core) '())
(check-equal? (map core-block-label (core-fun-blocks const-core))
              '((block 0)))
(check-equal? (core-block-term (car (core-fun-blocks const-core)))
              (core-instr 'ret #f (core-i 42)))

;; ---------------------------------------------------------------------------
;; scalar params + primitive

(define add-tf
  (make-typed-fun 'add "add"
                  (list (make-typed-formal 'x b32 "x")
                        (make-typed-formal 'y b32 "y"))
                  b32
                  (ret b32 (prim-e b32 '+ (list (varref b32 'x)
                                                 (varref b32 'y))))
                  #f))
(define add-plan
  (make-storage-plan
   (list (make-plan-vreg 0 'x b32 'param "x")
         (make-plan-vreg 1 'y b32 'param "y"))
   (list (make-plan-slot 0 'x 'param b32 "x")
         (make-plan-slot 1 'y 'param b32 "y"))
   (list (make-plan-param 0 'x 0)
         (make-plan-param 1 'y 1))
   '()))
(define-values (add-core add-diags)
  (lower-fun add-tf add-plan empty-decls))
(check-lowered add-core add-diags)
(check-equal? (length (core-fun-vregs add-core)) 3)
(check-equal? (length (core-fun-slots add-core)) 2)
(check-true
 (ormap (lambda (i) (eq? (core-instr-op i) 'load))
        (core-fun-instrs add-core)))
(check-true
 (ormap (lambda (i) (eq? (core-instr-op i) 'norm))
        (core-fun-instrs add-core)))

;; ---------------------------------------------------------------------------
;; direct call

(define call-decls
  (make-rt-declarations
   'm
   (list (make-fun-decl 'add 'add b32 (list b32 b32)))
   '()))
(define call-main
  (make-typed-fun 'main "main" '() b32
                  (ret b32 (call-e b32 'add (list (lit b32 1)
                                                  (lit b32 2))))
                  #f))
(define-values (call-core call-diags)
  (lower-fun call-main empty-plan call-decls))
(check-lowered call-core call-diags call-decls)
(check-true
 (ormap (lambda (i) (and (memq (core-instr-op i) '(call tailcall)) #t))
        (core-fun-instrs call-core)))
(define call-module
  (make-core-module 'm '() (list add-core call-core)))
(check-equal? (verify-core call-module) '())
(define call-result (run-module-backend call-module))
(check-equal? (cadr (assq 'diagnostics (cdr call-result))) '())

;; ---------------------------------------------------------------------------
;; if value

(define choose-tf
  (make-typed-fun 'choose "choose"
                  (list (make-typed-formal 'flag bool "flag"))
                  b32
                  (ret b32
                       (ast-if #f b32
                               (varref bool 'flag)
                               (lit b32 10)
                               (lit b32 20)))
                  #f))
(define choose-plan
  (make-storage-plan
   (list (make-plan-vreg 0 'flag bool 'param "flag"))
   (list (make-plan-slot 0 'flag 'param bool "flag"))
   (list (make-plan-param 0 'flag 0))
   '()))
(define-values (choose-core choose-diags)
  (lower-fun choose-tf choose-plan empty-decls))
(check-lowered choose-core choose-diags)
(check-true (> (length (core-fun-blocks choose-core)) 1))
(check-true
 (ormap (lambda (b)
          (eq? (core-instr-op (core-block-term b)) 'brz))
        (core-fun-blocks choose-core)))

;; ---------------------------------------------------------------------------
;; let / set! / while

(define loop-test
  (prim-e bool '< (list (varref b32 'i) (lit b32 3))))
(define loop-body
  (list
   (ast-set #f b32
            (place-var #f b32 'sum)
            (prim-e b32 '+ (list (varref b32 'sum) (varref b32 'i))))
   (ast-set #f b32
            (place-var #f b32 'i)
            (prim-e b32 '+ (list (varref b32 'i) (lit b32 1))))))
(define loop-while
  (ast-while #f void loop-test (ast-block #f void loop-body)))
(define loop-inner
  (begin-e void (list loop-while (ret void #f))))
(define loop-sum-let
  (ast-let #f void
           (list (make-let-binding 'sum b32 (lit b32 0)))
           loop-inner))
(define loop-tf
  (make-typed-fun 'loop "loop" '() void
                  (ast-let #f void
                           (list (make-let-binding 'i b32 (lit b32 0)))
                           loop-sum-let)
                  #f))

(define loop-plan
  (make-storage-plan
   (list (make-plan-vreg 0 'i b32 'local "i")
         (make-plan-vreg 1 'sum b32 'local "sum"))
   '() '() '()))
(define-values (loop-core loop-diags)
  (lower-fun loop-tf loop-plan empty-decls))
(check-lowered loop-core loop-diags)
(check-true (> (length (core-fun-blocks loop-core)) 3))
(check-true
 (ormap (lambda (i) (eq? (core-instr-op i) 'brz))
        (core-fun-instrs loop-core)))

;; ---------------------------------------------------------------------------
;; unreachable code is pruned

(define unreachable-tf
  (make-typed-fun 'u "u" '() b32
                  (begin-e b32
                           (list (ret b32 (lit b32 1))
                                 (lit b32 2)))
                  #f))
(define-values (unreachable-core unreachable-diags)
  (lower-fun unreachable-tf empty-plan empty-decls))
(check-lowered unreachable-core unreachable-diags)
(check-equal? (map core-block-label (core-fun-blocks unreachable-core))
              '((block 0)))

;; ---------------------------------------------------------------------------
;; globals

(define globals-decls
  (make-rt-declarations
   'm '()
   (list (make-global-decl 'g 'g b32))))
(define globals-plan
  (make-storage-plan
   (list (make-plan-vreg 0 'x b32 'local "x"))
   '() '() '()))
(define globals-tf
  (make-typed-fun 'main "main" '() void
                  (begin-e
                   void
                   (list
                    (ast-set #f b32 (place-var #f b32 'g) (lit b32 7))
                    (ast-let #f void
                             (list (make-let-binding 'x b32 (varref b32 'g)))
                             (ast-set #f b32 (place-var #f b32 'g) (varref b32 'x)))
                    (ret void #f)))
                  #f))
(define-values (globals-module globals-diags)
  (lower-module 'm globals-tf globals-plan globals-decls))
(check-equal? globals-diags '())
(check-equal? (verify-core globals-module) '())
(check-true
 (ormap (lambda (i) (eq? (core-instr-op i) 'global-get))
        (core-fun-instrs (car (core-module-funs globals-module)))))

;; ---------------------------------------------------------------------------
;; lambda-ptr / call-ptr

(define ptr-decls
  (make-rt-declarations
   'm
   (list (make-fun-decl 'callee 'callee b32 (list b32)))
   '()))
(define ptr-type (list 'lambda-ptr (list b32) b32))
(define ptr-plan
  (make-storage-plan
   (list (make-plan-vreg 0 'f ptr-type 'local "f"))
   '() '() '()))
(define ptr-tf
  (make-typed-fun 'main "main" '() b32
                  (ast-let #f b32
                           (list (make-let-binding
                                  'f ptr-type
                                  (ast-lambda-ptr #f ptr-type 'callee)))
                           (ret b32
                                (ast-call-ptr #f b32
                                              (ast-var #f ptr-type 'f)
                                              (list (lit b32 5)))))
                  #f))
(define-values (ptr-core ptr-diags)
  (lower-fun ptr-tf ptr-plan ptr-decls))
(check-lowered ptr-core ptr-diags ptr-decls)
(check-true
 (ormap (lambda (i) (and (memq (core-instr-op i)
                               '(call call-ptr tailcall tailcall-ptr)) #t))
        (core-fun-instrs ptr-core)))
(check-true
 (ormap (lambda (i)
          (and (eq? (core-instr-op i) 'const)
               (let ([v (list-ref (core-instr-args i) 1)])
                 (and (core-operand-global? v)
                      (equal? (core-operand-global-label v)
                              (call-desc-label 'callee))))))
        (core-fun-instrs ptr-core)))

;; ---------------------------------------------------------------------------
;; scalar field / index / deref stores

(define point-type '(struct Point))
(define array-type (list 'array b32 3))
(define ptr-b32 (list 'ptr b32))
(define places-decls
  (make-rt-declarations
   'm '() '()
   (list (make-struct-decl 'Point 8 4
                           (list (list 'x 0 b32)
                                 (list 'y 4 b32))))))
(define places-plan
  (make-storage-plan
   '()
   (list (make-plan-slot 0 'obj 'param point-type "obj")
         (make-plan-slot 1 'arr 'param array-type "arr")
         (make-plan-slot 2 'ptr 'param ptr-b32 "ptr"))
   (list (make-plan-param 0 'obj 0)
         (make-plan-param 1 'arr 1)
         (make-plan-param 2 'ptr 2))
   '()))
(define places-tf
  (make-typed-fun 'places "places"
                  (list (make-typed-formal 'obj point-type "obj")
                        (make-typed-formal 'arr array-type "arr")
                        (make-typed-formal 'ptr ptr-b32 "ptr"))
                  void
                  (begin-e
                   void
                   (list
                    (ast-set #f b32
                             (place-field #f b32 (place-var #f point-type 'obj) 'x)
                             (lit b32 1))
                    (ast-set #f b32
                             (place-index #f b32 (place-var #f array-type 'arr) (lit b32 1))
                             (lit b32 2))
                    (ast-set #f b32
                             (place-deref #f b32 (varref ptr-b32 'ptr))
                             (lit b32 3))
                    (ret void #f)))
                  #f))
(define-values (places-core places-diags)
  (lower-fun places-tf places-plan places-decls))
(check-lowered places-core places-diags places-decls)
(check-true
 (ormap (lambda (i) (eq? (core-instr-op i) 'lea))
        (core-fun-instrs places-core)))
(check-true
 (ormap (lambda (i) (and (eq? (core-instr-op i) 'binop)
                         (equal? (list-ref (core-instr-args i) 0) 'mul)))
        (core-fun-instrs places-core)))

;; ---------------------------------------------------------------------------
;; tail if / implicit return / when

(define pick-tf
  (make-typed-fun 'pick "pick"
                  (list (make-typed-formal 'flag bool "flag"))
                  b32
                  (ast-if #f b32
                          (varref bool 'flag)
                          (ret b32 (lit b32 1))
                          (ret b32 (lit b32 2)))
                  #f))
(define pick-plan
  (make-storage-plan
   (list (make-plan-vreg 0 'flag bool 'param "flag"))
   (list (make-plan-slot 0 'flag 'param bool "flag"))
   (list (make-plan-param 0 'flag 0))
   '()))
(define-values (pick-core pick-diags)
  (lower-fun pick-tf pick-plan empty-decls))
(check-lowered pick-core pick-diags)
(check-true (> (length (core-fun-blocks pick-core)) 1))
(check-true
 (for/and ([b (in-list (cdr (core-fun-blocks pick-core)))])
   (eq? (core-instr-op (core-block-term b)) 'ret)))

(define id-tf
  (make-typed-fun 'id "id"
                  (list (make-typed-formal 'x b32 "x"))
                  b32
                  (varref b32 'x)
                  #f))
(define id-plan
  (make-storage-plan
   (list (make-plan-vreg 0 'x b32 'param "x"))
   (list (make-plan-slot 0 'x 'param b32 "x"))
   (list (make-plan-param 0 'x 0))
   '()))
(define-values (id-core id-diags)
  (lower-fun id-tf id-plan empty-decls))
(check-lowered id-core id-diags)
(check-equal? (core-instr-op
               (core-block-term (car (core-fun-blocks id-core))))
              'ret)

(define when-set
  (ast-set #f b32 (place-var #f b32 'i) (lit b32 1)))
(define when-body
  (begin-e void (list (ast-when #f void (lit bool #t) (ast-block #f void (list when-set)))
                      (ret void #f))))
(define when-tf
  (make-typed-fun 'w "w" '() void
                  (ast-let #f void
                           (list (make-let-binding 'i b32 (lit b32 0)))
                           when-body)
                  #f))

(define when-plan
  (make-storage-plan
   (list (make-plan-vreg 0 'i b32 'local "i"))
   '() '() '()))
(define-values (when-core when-diags)
  (lower-fun when-tf when-plan empty-decls))
(check-lowered when-core when-diags)
(check-true
 (ormap (lambda (i) (eq? (core-instr-op i) 'brz))
        (core-fun-instrs when-core)))

; ---------------------------------------------------------------------------
;; val is an opaque raw word; rt has no GC, so it is register-allocatable.

(define val-plan
  (make-storage-plan
   (list (make-plan-vreg 0 'x 'val 'param "x"))
   (list (make-plan-slot 0 'x 'param 'val "x"))
   (list (make-plan-param 0 'x 0))
   '()))
(define val-tf
  (make-typed-fun 'v "v"
                  (list (make-typed-formal 'x 'val "x"))
                  'val
                  (varref 'val 'x)
                  #f))
(define-values (val-core val-diags)
  (lower-fun val-tf val-plan empty-decls))
(check-lowered val-core val-diags)

;; ---------------------------------------------------------------------------
;; unary ops: neg is 0 - x and narrow results are normalized

(define neg-tf
  (make-typed-fun 'neg "neg" '() b32
                  (ret b32 (prim-e b32 'neg (list (lit b32 5))))
                  #f))
(define-values (neg-core neg-diags)
  (lower-fun neg-tf empty-plan empty-decls))
(check-lowered neg-core neg-diags)
(define neg-sub
  (findf (lambda (i) (and (eq? (core-instr-op i) 'binop)
                          (eq? (list-ref (core-instr-args i) 0) 'sub)))
         (core-fun-instrs neg-core)))
(check-not-false neg-sub)
(check-equal? (drop (core-instr-args neg-sub) 1)
              (list (core-v 0) (core-i 0) (core-i 5)))
(check-true
 (ormap (lambda (i) (eq? (core-instr-op i) 'norm))
        (core-fun-instrs neg-core)))

;; conversion to char normalizes to the projected b32 unsigned core type
(define char-conv-tf
  (make-typed-fun 'charcast "charcast" '() 'char
                  (ret 'char
                       (ast-prim #f 'char 'truncate
                                 (list (make-prim-type 'char) (lit '(bnum 64 #f) 258))))
                  #f))
(define-values (char-conv-core char-conv-diags)
  (lower-fun char-conv-tf empty-plan empty-decls))
(check-lowered char-conv-core char-conv-diags)
(check-true
 (ormap (lambda (i)
          (and (eq? (core-instr-op i) 'norm)
               (equal? (list-ref (core-instr-args i) 2) '(bnum 32 #f))))
        (core-fun-instrs char-conv-core)))

(printf "tests/rt/lower: ok\n")
