#lang racket/base

;; rt compile-time scalar constants implemented as ordinary macros.
;;
;; A zero-argument macro expands to a literal at the use site, so it adds no
;; runtime function, global, or call.  Racket-style phase (`begin-for-syntax`)
;; can compute values at expansion time.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         "../../compiler/backend/api.rkt"
         "../../compiler/driver/driver.rkt")

(define (core-fun-by-label m l)
  (findf (lambda (f) (equal? (core-fun-label f) l)) (core-module-funs m)))
(define (core-ret-imm fun)
  (define term (core-block-term (car (core-fun-blocks fun))))
  (and (eq? (core-instr-op term) 'ret)
       (let ([v (car (core-instr-args term))])
         (and (core-operand-imm? v) (core-operand-imm-value v)))))

(define src
  "(module app rt
     (require (rename-in lib [base base2] [computed computed] [yes yes] [nl nl] [f f] [sum sum] [flag flag] [nl-code nl-code]))
     (define (b64 g) (base2))
     (define (main) b64 (return (+ (sum) (f) g)))
     (provide main))
   (module lib rt
     (define-syntax base
       (syntax-rules () [(_) 7]))
     (begin-for-syntax
       (define shift 3))
     (define-syntax computed
       (lambda (stx) (datum->syntax stx (+ 10 shift))))
     (define-syntax yes (syntax-rules () [(_) #t]))
     (define-syntax nl (syntax-rules () [(_) #\\newline]))
     (define (f) b64 (return (+ (base) (computed))))
     (define (sum) b64 (return (+ (base) (computed))))
     (define (flag) bool (return (yes)))
     (define (nl-code) char (return (nl)))
     (provide base computed yes nl f sum flag nl-code))")

(define c (compile-rt-source src 'macro-const.rt))
(check-true (compilation? c))
(define core (compilation-core-module c))
(check-equal? (verify-core core) '())
;; compile-time constants add no runtime globals/functions
(check-equal? (map core-fun-label (core-module-funs core))
              '((app main) #%image-init (lib f) (lib sum) (lib flag) (lib nl-code)))
(check-equal? (map core-global-label (core-module-globals core)) '((app g)))
(define g-global
  (findf (lambda (g) (equal? (core-global-label g) '(app g)))
          (core-module-globals core)))
(check-equal? (core-global-init g-global) (core-i 7))
(check-equal? (core-ret-imm (core-fun-by-label core '(lib f))) 20)
(check-equal? (core-ret-imm (core-fun-by-label core '(lib sum))) 20)
(check-equal? (core-ret-imm (core-fun-by-label core '(lib flag))) 1)
(check-equal? (core-ret-imm (core-fun-by-label core '(lib nl-code))) 10)

;; A mixed runtime/macro module can re-export macro constants with the same
;; provide selectors as scheme modules; rt value projection skips macro-only
;; names while macro projection handles rename/prefix.
(define selector-src
  "(module app rt
     (require (rename-in mid [b b2] [p:computed pc]))
     (define (main) b64 (return (+ (b2) (pc))))
     (provide main))
   (module mid rt
     (require lib)
     (define (g) b64 (return (base)))
     (provide (rename-out [base b]) (prefix-out p: computed) g f))
   (module lib rt
     (define-syntax base (syntax-rules () [(_) 5]))
     (define-syntax computed (syntax-rules () [(_) 6]))
     (define (f) b64 (return (+ (base) (computed))))
     (provide base computed f))")
(define cs (compile-rt-source selector-src 'macro-const-select.rt))
(check-true (compilation? cs))
(check-equal? (verify-core (compilation-core-module cs)) '())
(check-equal? (core-ret-imm
               (core-fun-by-label (compilation-core-module cs) '(app main)))
              11)

;; Wrong macro arity remains an expansion diagnostic.
(define bad-raised?
  (with-handlers ([exn:fail? (lambda (_e) #t)])
    (compile-rt-source
     "(module m rt
        (define-syntax c (syntax-rules () [(_) 1]))
        (define (main) b64 (return (c 1)))
        (provide main))"
     'macro-const-bad.rt)
    #f))
(check-true bad-raised?)

(printf "tests/rt/macro-const: ok\n")
