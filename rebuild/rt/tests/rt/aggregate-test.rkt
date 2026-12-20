#lang racket/base

;; Aggregate value lowering/backend slice: struct make/read/set, aggregate
;; params/returns with hidden sret, frame layout and emit.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../compiler/backend/api.rkt"
         "../../frontend/api.rkt")

(define b32 '(bnum 32 #t))
(define s64 '(bnum 64 #t))
(define point-type '(struct Point))
(define ptr-point (list 'ptr point-type))

(define (lit t n) (ast-literal #f t n))
(define (v i) (core-v i))
(define (s i) (core-s i))
(define (im n) (core-i n))

(define decls
  (make-rt-declarations
   'm
   (list (make-fun-decl 'mk 'mk point-type '())
         (make-fun-decl 'main 'main b32 '()))
   '()
   (list (make-struct-decl 'Point 8 4
                           (list (list 'x 0 b32)
                                 (list 'y 4 b32))))))

(define mk-plan
  (make-storage-plan
   '()
   (list (make-plan-slot 0 'sret 'sret ptr-point "sret"))
   '()
   (list 0)))
(define mk-tf
  (make-typed-fun 'mk "mk" '() point-type
                  (ast-return #f point-type
                              (ast-make #f point-type point-type
                                        (list (cons 'x (lit b32 3))
                                              (cons 'y (lit b32 4)))))
                  #f))

(define main-plan
  (make-storage-plan
   '()
   (list (make-plan-slot 0 'p 'local point-type "p"))
   '()
   '()))
(define main-tf
  (make-typed-fun 'main "main" '() b32
                  (ast-let #f b32
                           (list (make-let-binding 'p point-type
                                                   (ast-call #f point-type 'mk '())))
                           (ast-return #f b32
                                       (ast-read #f b32
                                                 (place-field #f b32
                                                              (place-var #f point-type 'p)
                                                              'x))))
                  #f))

(define-values (mk-core mk-diags) (lower-fun mk-tf mk-plan decls))
(check-equal? mk-diags '())
(check-equal? (verify-core (make-core-module 'm '() (list mk-core))) '())
(check-true (ormap (lambda (i) (and (eq? (core-instr-op i) 'copy-bytes)
                                    (= 8 (core-operand-imm-value
                                          (list-ref (core-instr-args i) 2)))))
                   (core-fun-instrs mk-core)))
(define mk-layout (frame-fun mk-core))
(check-equal? (frame-layout-size mk-layout) 40)
(check-equal? (type-size '(struct Point 8 4)) 8)
(check-equal? (type-align '(struct Point 8 4)) 4)

(define-values (main-core main-diags) (lower-fun main-tf main-plan decls))
(check-equal? main-diags '())
(define mod (make-core-module 'm '() (list main-core mk-core)))
(check-equal? (verify-core mod) '())
(define result (run-module-backend mod))
(check-equal? (cadr (assq 'diagnostics (cdr result))) '())
(check-true (asm? (cadr (assq 'asm (cdr result)))))

;; caller makes Point param and callee modifies its own copy; caller original stays
(define modify-decls
  (make-rt-declarations
   'm
   (list (make-fun-decl 'modify 'modify point-type (list point-type)))
   '()
   (list (make-struct-decl 'Point 8 4
                           (list (list 'x 0 b32) (list 'y 4 b32))))))
(define modify-plan
  (make-storage-plan
   '()
   (list (make-plan-slot 0 'p 'param point-type "p")
         (make-plan-slot 1 'sret 'sret ptr-point "sret"))
   (list (make-plan-param 0 'p 0))
   (list 1)))
(define modify-tf
  (make-typed-fun 'modify "modify"
                  (list (make-typed-formal 'p point-type "p"))
                  point-type
                  (ast-begin #f point-type
                             (list
                              (ast-set #f b32
                                       (place-field #f b32
                                                    (place-var #f point-type 'p) 'y)
                                       (lit b32 99))
                              (ast-return #f point-type
                                          (ast-var #f point-type 'p))))
                  #f))
(define-values (modify-core modify-diags)
  (lower-fun modify-tf modify-plan modify-decls))
(check-equal? modify-diags '())
(check-equal? (verify-core (make-core-module 'm '() (list modify-core))) '())
(define modify-result
  (run-module-backend (make-core-module 'm '() (list modify-core))))
(check-equal? (cadr (assq 'diagnostics (cdr modify-result))) '())
(define modify-asm-items (asm-items (cadr (assq 'asm (cdr modify-result)))))
;; aggregate param copy loop exists (byte copy label/instructions)
(check-true (ormap (lambda (i) (and (asm-insn? i)
                                    (eq? (asm-insn-mnemonic i) 'lbu)))
                   modify-asm-items))

;; struct scalar field place still lowers; array literal builds element stores
(define arr-type (make-array b32 3))
(define arr-plan
  (make-storage-plan
   '()
   (list (make-plan-slot 0 'a 'local arr-type "a"))
   '() '()))
(define arr-tf
  (make-typed-fun 'arr "arr" '() b32
                  (ast-let #f b32
                           (list (make-let-binding
                                  'a arr-type
                                  (ast-array-of #f arr-type b32
                                                (list (lit b32 1)
                                                      (lit b32 2)
                                                      (lit b32 3)))))
                           (ast-return #f b32
                                       (ast-read #f b32
                                                 (place-index #f b32
                                                              (place-var #f arr-type 'a)
                                                              (lit b32 1)))))
                  #f))
(define-values (arr-core arr-diags)
  (lower-fun arr-tf arr-plan decls))
(check-equal? arr-diags '())
(check-equal? (verify-core (make-core-module 'm '() (list arr-core))) '())
(check-true (ormap (lambda (i) (eq? (core-instr-op i) 'zero-bytes))
                   (core-fun-instrs arr-core)))

;; Array indexing must use the same alignment-padded stride as array layout.
;; Padded has size 9 and align 8, so its array stride is 16 (not 9).
(define padded-type '(struct Padded))
(define padded-array-type (make-array padded-type 2))
(define padded-decls
  (make-rt-declarations
   'm
   (list (make-fun-decl 'idx 'idx b32 '()))
   '()
   (list (make-struct-decl 'Padded 9 8
                           (list (list 'x 0 b32))))))
(define padded-plan
  (make-storage-plan
   '()
   (list (make-plan-slot 0 'a 'aggregate padded-array-type "a"))
   '() '()))
(define padded-tf
  (make-typed-fun 'idx "idx" '() b32
                  (ast-return #f b32
                              (ast-read #f b32
                                        (place-index #f b32
                                                     (place-var #f padded-array-type 'a)
                                                     (lit '(bnum 64 #t) 1))))
                  #f))
(define-values (padded-core padded-diags)
  (lower-fun padded-tf padded-plan padded-decls))
(check-equal? padded-diags '())
(check-true
 (ormap (lambda (i)
          (and (eq? (core-instr-op i) 'binop)
               (eq? (car (core-instr-args i)) 'mul)
               (equal? (last (core-instr-args i)) (im 16))))
        (core-fun-instrs padded-core)))

(printf "tests/rt/aggregate: ok\n")
