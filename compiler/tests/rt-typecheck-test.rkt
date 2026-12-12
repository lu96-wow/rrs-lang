#lang racket/base
(require rackunit racket/list "../typecheck/api.rkt" "../liveness/api.rkt" "../regalloc/api.rkt" "../asm-region/api.rkt" "../layout/api.rkt" "../backend/api.rkt" "../lang/rt/api.rkt" "../lang/asm/api.rkt" "../common/api.rkt" "../core/api.rkt" "../types/api.rkt" "../frontend/api.rkt" "../driver/api.rkt")






(define (compile-rt src)
  (define pa (analyze-program (expand-rt-program (read-syntax-string src))))
  (define path (car (program-analysis-runtime-order pa)))
  (define decls (hash-ref (program-analysis-declarations pa) path))
  (define body (hash-ref (program-analysis-bodies pa) path))
  (define iface (hash-ref (program-analysis-interfaces pa) path))
  (define m (parse-rt-module path decls body
                             #:exports (module-interface-value-exports iface)))
  (typecheck-module m))

(define m1
  (compile-rt "(module m rt
                 (define-fun add ((s64 a) (s64 b)) s64
                   (return (+ a b)))
                 (define-var (s64 g) 1)
                 (define (s64 h) 2)
                 (provide add g h))"))

(define add
  (findf (lambda (d) (and (define-fun-expr? d)
                          (eq? (key-name (define-fun-expr-key d)) 'add)))
         (rt-module-defs m1)))
(define ret (car (begin-expr-exprs (define-fun-expr-body add))))
(check-true (return-expr? ret))
(check-true (type-equal? (return-expr-type ret) (int-type-by-name 's64)))

;; Front-end identity and check core are separate: addr is not b64, but the
;; checker sees the same bnum(64,#f) core.
(define b64-type (int-type-by-name 'b64))
(check-false (type-equal? addr-type b64-type))
(check-true (check-core-equal? (type->check-core addr-type)
                               (type->check-core b64-type)))
(check-equal? (type->string addr-type) "addr")
(check-equal? (type->string ptr-type) "addr")

;; addr/b64 are interchangeable in type checking, including as load bases.
(check-true
 (program-analysis?
  (analyze-program
   (expand-rt-program
    (read-syntax-string
     "(module m rt
        (struct S ((x s64)))
        (define-fun f ((b64 p)) s64
          (define-var (addr q) p)
          (define-var (b64 x) q)
          (return (field-ref x S x)))
        (provide f))")))))

;; An integer literal in an address position gets the addr front-end type, so
;; the old explicit (b64->ptr #x...) bridge is unnecessary.
(check-true
 (program-analysis?
  (analyze-program
   (expand-rt-program
    (read-syntax-string
     "(module m rt
        (layout-struct Uart (size 4) (align 4) ((thr b8 0)))
        (define-fun f () void
          (set! (field-ref #x10000000 Uart thr) 65)
          (return))
        (provide f))")))))

;; Distinct nominal structs keep distinct check cores even with equal layouts.
(define s1 (make-struct-type 'S1 (list (list 'x (int-type-by-name 's64) 0))))
(define s2 (make-struct-type 'S2 (list (list 'x (int-type-by-name 's64) 0))))
(check-false (check-core-equal? (type->check-core s1) (type->check-core s2)))

;; type datums are recursively pure data and round-trip.
(for ([t (in-list (list addr-type
                        (make-array-type (int-type-by-name 's64) 4)
                        s1))])
  (check-true (equal? (datum->type (type->datum t)) t)))

;; Type mismatch is rejected.
(check-exn exn:fail?
           (lambda ()
             (compile-rt "(module m rt
                            (define-fun bad ((s64 a)) s64 (return true))
                            (provide bad))")))

;; if branches must join.
(check-exn exn:fail?
           (lambda ()
             (compile-rt "(module m rt
                            (define-fun bad ((bool c)) s64
                              (return (if c 1 false)))
                            (provide bad))")))


;; lambda-ptr carries the target function in its type.  It can be stored and
;; passed, but only the exact target type is assignable.
(check-true
 (program-analysis?
  (analyze-program
   (expand-rt-program
    (read-syntax-string
     "(module m rt
        (define-fun add ((s64 a) (s64 b)) s64 (return (+ a b)))
        (define-fun sub ((s64 a) (s64 b)) s64 (return (- a b)))
        (lambda-ptr op add)
        (define-fun call (((lambda-ptr add) f)) s64
          (return (lambda-ptr-call f 1 2)))
        (define-fun use () s64 (return (call op)))
        (provide call use))")))))

;; Same signature but different target is a type error.
(check-exn exn:fail?
           (lambda ()
             (compile-rt
              "(module m rt
                 (define-fun add ((s64 a) (s64 b)) s64 (return (+ a b)))
                 (define-fun sub ((s64 a) (s64 b)) s64 (return (- a b)))
                 (lambda-ptr op add)
                 (define-fun bad () s64
                   (set! op (lambda-ptr sub))
                   (return 0))
                 (provide bad))")))

;; lambda-ptr is a 64-bit raw value; bitcast to/from b64 keeps the target type.
(check-true
 (program-analysis?
  (analyze-program
   (expand-rt-program
    (read-syntax-string
     "(module m rt
        (define-fun add ((s64 a) (s64 b)) s64 (return (+ a b)))
        (lambda-ptr op add)
        (define-fun call ((b64 raw)) s64
          (return (lambda-ptr-call (bitcast (lambda-ptr add) raw) 1 2)))
        (define-fun use () s64
          (return (call (bitcast b64 op))))
        (provide use))")))))


;; lambda-ptr type carries target identity and serializes as pure data.
(define lpt (lambda-ptr-type '(m add)))
(check-true (type-equal? (datum->type (type->datum lpt)) lpt))
(check-false (type-equal? lpt (lambda-ptr-type '(m sub))))


;; Function signatures are letrec: all function labels are pre-bound, so
;; mutually recursive lambda-ptr signatures resolve regardless of source order.
(check-true
 (program-analysis?
  (analyze-program
   (expand-rt-program
    (read-syntax-string
     "(module m rt
        (define-fun f (((lambda-ptr g) cb)) s64
          (return 0))
        (define-fun g (((lambda-ptr f) cb)) s64
          (return 1))
        (provide f g))")))))

;; A struct field may name a function declared later; lambda-ptr stores only the
;; target label, so there is no type/signature cycle.
(check-true
 (program-analysis?
  (analyze-program
   (expand-rt-program
    (read-syntax-string
     "(module m rt
        (struct S ((cb (lambda-ptr f))))
        (define-fun f (((struct S) s)) s64 (return 0))
        (provide f S))")))))

(printf "rt-typecheck-test: ok\n")
