#lang racket/base

;; BIR 类型/宽度校验：valid lowering 通过；手工破坏后能报错。

(require rackunit
         racket/list
         "../../rt/api.rkt"
         "../../bir/api.rkt"
         "../../syntax/api.rkt")

(define (lower-src str)
  (define m (parse-rt-program (stx->datum (car (read-syntax-string str)))))
  (lower-module (typecheck-module m)))

(define (code-of b name)
  (findf (lambda (c) (eq? (key-name (bir-code-sym c)) name))
         (bir-module-codes b)))

(define (slot-of l name)
  (findf (lambda (s) (eq? (slot-name s) name))
         (frame-layout-slots l)))

(define src "(module m rt
  (define-fun f ((b8 a) (s64 b)) s64
    (return b)))")

(define b (lower-src src))
(verify-module b)     ; valid

(define f (code-of b 'f))
(define l (bir-code-layout f))
(define a (slot-of l 'a))
(define bb (slot-of l 'b))

(define (bad-code blocks)
  (struct-copy bir-code f [entry 0] [blocks blocks]))

(define (bad-block instrs term)
  (list (bir-block 0 instrs term)))

(define (fails? thunk)
  (with-handlers ([exn:fail? (lambda (_e) #t)])
    (thunk)
    #f))

;; i-mov 宽度不一致
(check-true
 (fails?
  (lambda ()
    (verify-module
     (bir-module '(m) '()
                 (list (bad-code
                        (bad-block (list (i-mov bb a)) (i-ret bb)))))))))

;; i-binop 类型不一致
(check-true
 (fails?
  (lambda ()
    (verify-module
     (bir-module '(m) '()
                 (list (bad-code
                        (bad-block (list (i-binop 'add bb a a)) (i-ret bb)))))))))

;; i-ret 类型不一致
(check-true
 (fails?
  (lambda ()
    (verify-module
     (bir-module '(m) '()
                 (list (bad-code
                        (bad-block '() (i-ret a)))))))))

;; i-cmp 结果必须是 bool
(check-true
 (fails?
  (lambda ()
    (verify-module
     (bir-module '(m) '()
                 (list (bad-code
                        (bad-block (list (i-cmp 'eq bb a a)) (i-ret bb)))))))))

(printf "bir-verify-test: ok\n")
