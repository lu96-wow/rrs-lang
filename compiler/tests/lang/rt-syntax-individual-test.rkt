#lang racket/base

;; rt syntax tests: single surface forms in isolation.
;;
;; Each case isolates one grammar production from design/rt-syntax.md, with
;; positive and negative examples.  Cross-form interactions live in
;; rt-syntax-combination-test.rkt.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/string
         racket/vector
         "../../common/api.rkt"
         "../../common/diagnostics.rkt"
         "../../lang/rt/frontend.rkt"
         "../../lang/rt/ast.rkt"
         (prefix-in drv: "../../driver.rkt"))

;; ---------------------------------------------------------------------------
;; helpers

(define (fn-mod body [ret 'b64])
  (format "(module (app) rt (define (main) ~a ~a) (entry main))"
          ret body))

(define (mod body)
  (string-append "(module (app) rt "
                 body
                 " (define (main) b64 1) (entry main))"))

(define (compile-ok src [entry '(app)])
  (define-values (p d)
    (compile-rt-source/diags src '<syntax-individual> #:entry entry))
  (unless p
    (eprintf "compile failed: ~a\nSRC:\n~a\n" (diagnostics->string d) src))
  (check-not-false p)
  p)

(define (compile-err src [entry '(app)] [rx #f])
  (define-values (p d)
    (compile-rt-source/diags src '<syntax-individual> #:entry entry))
  (unless (not p)
    (eprintf "expected failure but compiled: ~a\n" src))
  (check-false p)
  (check-true (pair? d))
  (when rx
    (define txt (diagnostics->string d))
    (unless (regexp-match? rx txt)
      (eprintf "diagnostic mismatch for ~a\n  expected ~a\n  got ~a\n"
               src rx txt))
    (check-true (regexp-match? rx txt)))
  (void))

(define (full-ok src [entry '(app)])
  (define-values (image iface artifact)
    (drv:compile-rt-source/all src '<syntax-individual> #:entry entry))
  (check-true (bytes? image))
  (check-true (> (bytes-length image) 0))
  (void))

(define (full-err src [entry '(app)] [rx #f])
  (with-handlers
      ([diagnostic-exn?
        (lambda (e)
          (define d (diagnostic-exn-diagnostics e))
          (check-true (pair? d))
          (when rx
            (define txt (diagnostics->string d))
            (unless (regexp-match? rx txt)
              (eprintf "diagnostic mismatch\n  expected ~a\n  got ~a\n"
                       rx txt))
            (check-true (regexp-match? rx txt)))
          (void))]
       [exn:fail?
        (lambda (e)
          (eprintf "unexpected exception type: ~a\n" (exn-message e))
          (raise e))])
    (drv:compile-rt-source/all src '<syntax-individual> #:entry entry)
    (error 'full-err "expected failure, program compiled: ~a" src)))

;; ---------------------------------------------------------------------------
;; 1. reader: brackets, comments, atoms, rejected literals

(void
 (compile-ok
  #<<RTREADER
(module [app] rt
  ; line comment
  #| nested #| block |# comment |#
  #;(define (b64 ignored) 0)
  (define (ten (b64 unused)) s64 #x10)
  (define (main) s64
    {let (((s64 i) #b101)
          ((s64 j) #o17)
          ((s64 k) -5)
          ((bool b) #true)
          ((bool c) #false))
      (+ i j k (if b (ten 0) 0) (if c 1 2))})
  (entry main))
RTREADER
  ))

;; escaped symbol can be a spelling
(void
 (compile-ok
  "(module (app) rt
     (define (b64 |odd name|) 7)
     (define (main) b64 |odd name|)
     (entry main))"))

;; reader rejects quote syntax directly
(compile-err "(module (app) rt (define (main) b64 'x) (entry main))"
             '(app) #rx"quote")
(compile-err "(module (app) rt (define (main) b64 `x) (entry main))"
             '(app) #rx"quote")
(compile-err "(module (app) rt (define (main) b64 ,x) (entry main))"
             '(app) #rx"quote")

;; reader rejects non-integer numeric datums
(compile-err "(module (app) rt (define (main) b64 1.5) (entry main))"
             '(app) #rx"integer")
(compile-err "(module (app) rt (define (main) b64 1/2) (entry main))"
             '(app) #rx"integer")

;; bracket/comment errors
(compile-err "(module (app) rt (define (main) b64 1))]" '(app))
(compile-err "(module (app) rt #| unterminated" '(app))
(compile-err "rt #;" '[none])

;; high-level literals are reader-recognized but rejected by rt parse
(compile-err (fn-mod "\"hi\"") '(app) #rx"literal")
(compile-err (fn-mod "#\\a") '(app) #rx"literal")
(compile-err (fn-mod "#u8(1 2)") '(app) #rx"literal")
(compile-err (fn-mod "#(1 2)") '(app) #rx"literal")
(compile-err (fn-mod "(#%string 104 105)") '(app) #rx"literal")
(compile-err (fn-mod "(#%utf8 a)") '(app) #rx"literal")
(compile-err (fn-mod "(#%bytes 1)") '(app) #rx"literal")
(compile-err (fn-mod "(#%vector 1)") '(app) #rx"literal")

;; shorthand source file: first datum is the bare token `rt`
(void
 (let-values ([(p d) (compile-rt-source/diags
                       "rt\n(define (main) b64 1)\n(entry main)\n"
                       '<short-hand>)])
   (check-true (and p #t))
   (check-equal? d '())))

;; duplicate module path, bad language, unknown top-level expression
(compile-err "(module (a) rt (define (b64 f) 1) (entry f))
              (module (a) rt (define (b64 g) 2) (entry g))"
             '(a))
(compile-err "(module (app) scheme (define (main) 1))" '(app))
(compile-err "(module (app) rt (+ 1 2) (define (main) b64 1) (entry main))"
             '(app) #rx"top-level")

;; ---------------------------------------------------------------------------
;; 2. module protocol: require/provide/replace

;; path forms: relative list path and absolute list path are distinct
(void
 (compile-ok
  "(module (lib) rt (define (b64 f) 1) (provide f))
   (module (app) rt (require (lib)) (define (main) b64 f) (entry main))"))

(compile-err
 "(module (/ lib) rt (define (b64 f) 1) (provide f))
  (module (app) rt (require (lib)) (define (main) b64 f) (entry main))"
 '(app) #rx"unknown.*module")

;; require projections
(void
 (compile-ok
  "(module (lib) rt
     (struct S ((b64 x)))
     (define (b64 a) 1)
     (provide S a))
   (module (app) rt
     (require (prefix-in l: (only-in (lib) (value a) (type S))))
     (define (main) b64
       (let (((l:S s) (make l:S (x l:a))))
         (field-ref s x)))
     (entry main))"))

(void
 (compile-ok
  "(module (lib) rt
     (define (b64 a) 1)
     (define (b64 b) 2)
     (provide a b))
   (module (app) rt
     (require (rename-in (lib) (a c)))
     (define (main) b64 c)
     (entry main))"))

(void
 (compile-ok
  "(module (lib) rt
     (define (b64 a) 1)
     (define (b64 b) 2)
     (provide a b))
   (module (app) rt
     (require (except-in (lib) b))
     (define (main) b64 a)
     (entry main))"))

(void
 (compile-ok
  "(module (lib) rt (define (b64 a) 1) (provide a))
   (module (mid) rt
     (require (lib))
     (provide (all-from-out (lib)) (prefix-out p: (rename-out (a aa))))
     (define (b64 unused) 0))
   (module (app) rt
     (require (only-in (mid) a p:aa))
     (define (main) b64 (+ a p:aa))
     (entry main))"
  '(app)))

;; nested Racket-style require specs: rename-in/only-in/except-in wrap any spec
(void
 (compile-ok
  "(module (lib) rt
     (struct S ((b64 x)))
     (define (b64 a) 1)
     (define (b64 b) 2)
     (provide (struct-out S) a b))
   (module (app) rt
     (require (rename-in (prefix-in p: (except-in (lib) b)) (p:a c)))
     (define (main) b64 c)
     (entry main))"))

(void
 (compile-ok
  "(module (lib) rt
     (struct S ((b64 x)))
     (define (b64 a) 1)
     (provide (struct-out S) a))
   (module (app) rt
     (require (only-in (prefix-in p: (lib)) (value p:a) (type p:S)))
     (define (main) b64
       (let (((p:S s) (make p:S (x p:a))))
         (field-ref s x)))
     (entry main))"))

(void
 (compile-ok
  "(module (a) rt (define (b64 fa) 1) (provide fa))
   (module (b) rt (define (b64 fb) 2) (provide fb))
   (module (app) rt
     (require (combine-in (only-in (a) fa) (prefix-in b: (only-in (b) fb))))
     (define (main) b64 (+ fa b:fb))
     (entry main))"))

;; same provider binding identity imported twice is idempotent; different
;; identity with same local name conflicts (no implicit shadowing)
(void
 (compile-ok
  "(module (lib) rt (define (b64 a) 1) (provide a))
   (module (app) rt
     (require (lib) (only-in (lib) a))
     (define (main) b64 a)
     (entry main))"))

(compile-err
 "(module (a) rt (define (b64 x) 1) (provide x))
  (module (b) rt (define (b64 x) 2) (provide x))
  (module (app) rt
    (require (a) (b))
    (define (main) b64 x)
    (entry main))"
 '(app) #rx"conflicting rt value binding")

;; provide selector shapes
(void
 (compile-ok
  "(module (lib) rt
     (struct S ((b64 x)))
     (define (b64 a) 1)
     (define (b64 b) 2)
     (define (b64 c) 3)
     (provide (struct-out S)
              (except-out (all-defined-out) c)
              (rename-out (a aa))
              (prefix-out p: (value b)))
     (provide (all-from-out (lib))))
   (module (app) rt
     (require (lib))
     (define (main) b64
       (let (((S s) (make S (x aa))))
         (+ (field-ref s x) p:b)))
     (entry main))"))

;; provide value/type spaces are separate
(void
 (compile-ok
  "(module (lib) rt
     (struct S ((b64 x)))
     (define (b64 S) 5)
     (provide (type S) (value S)))
   (module (app) rt
     (require (lib))
     (define (main) b64
       (let (((S s) (make S (x S))))
         (field-ref s x)))
     (entry main))"))

;; top-level begin is a container; begin can itself contain provide/require
(void
 (compile-ok
  "(module (lib) rt
     (begin (define (b64 a) 1) (define (b64 b) 2))
     (begin (provide a b)))
   (module (app) rt
     (begin (require (lib)))
     (define (main) b64 (+ a b))
     (entry main))"))

;; nested provide selectors incl combine-out
(void
 (compile-ok
  "(module (lib) rt
     (struct S ((b64 x)))
     (define (b64 a) 1)
     (define (b64 b) 2)
     (provide (combine-out
               (struct-out S)
               (prefix-out p: (rename-out (a aa)))
               (value b))))
   (module (app) rt
     (require (lib))
     (define (main) b64
       (let (((S s) (make S (x (+ p:aa b)))))
         (field-ref s x)))
     (entry main))"))

;; macro exports compose with the same nested require/provide specs
(void
 (full-ok
  "(module (mlib) rt
     (define-syntax twice (syntax-rules () [(_ e) (begin e e)]))
     (provide (combine-out (prefix-out m: twice))))
   (module (app) rt
     (require (rename-in (only-in (mlib) (macro m:twice)) (m:twice twice2)))
     (define (main) b64
       (let (((b64 x) 0))
         (begin (twice2 (set! x (+ x 1))) x)))
     (entry main))"))

;; malformed provide/require
(compile-err "(module (app) rt (define (b64 f) 1) (provide nope) (entry f))"
             '(app) #rx"undefined")
(compile-err "(module (app) rt (require (missing)) (define (main) b64 1) (entry main))"
             '(app) #rx"unknown.*module")
(compile-err "(module (lib) rt (define (b64 f) 1) (provide f))
              (module (app) rt
                (require (only-in (lib) (type f)))
                (define (main) b64 1) (entry main))"
             '(app) #rx"export not found")
(compile-err "(module (app) rt (provide (label x)) (define (main) b64 1) (entry main))"
             '(app) #rx"label")
(compile-err "(module (lib) rt (define (b64 f) 1) (provide f))
              (module (app) rt
                (require (lib))
                (define (b64 f) 2)
                (define (main) b64 1) (entry main))"
             '(app) #rx"duplicate|conflict")

;; conflicting exports without replace
(compile-err
 "(module (app) rt
    (define (b64 f) 1)
    (define (b64 h) 2)
    (provide (rename-out (f same)) (rename-out (h same)))
    (define (main) b64 1) (entry main))"
 '(app) #rx"conflict")

;; exporting the same binding identity twice is not a conflict
(void
 (compile-ok
  "(module (lib) rt
     (struct S ((b64 x)))
     (define (b64 f) 1)
     (define (dummy) b64 1)
     (provide f (rename-out (f f)) (struct-out S) (all-defined-out)))"
  '(lib)))

;; replace covers top-level definition/import/export
(void
 (compile-ok
  "(module (app) rt
     (define (b64 f) 1)
     (replace (define (b64 f) 2))
     (provide f)
     (replace (provide (rename-out (f g))))
     (define (main) b64 f)
     (entry main))"))

(void
 (compile-ok
  "(module (lib) rt (define (b64 f) 1) (provide f))
   (module (app) rt
     (require (lib))
     (replace (define (b64 f) 9))
     (define (main) b64 f)
     (entry main))"))

(void
 (compile-ok
  "(module (lib) rt (define (b64 f) 1) (provide f))
   (module (app) rt
     (replace (require (rename-in (lib) (f imported))))
     (define (main) b64 imported)
     (entry main))"))

(compile-err (fn-mod "(replace (define (b64 x) 1))") '(app) #rx"replace")
(compile-err "(module (app) rt (replace (define (b64 x) 1) (define (b64 y) 2)) (define (main) b64 1) (entry main))"
             '(app) #rx"replace")

;; entry overloads
(compile-err "(module (app) rt (entry main) (define (main (b64 x)) b64 x))"
             '(app) #rx"no parameters")
(compile-err "(module (app) rt (entry nope) (define (main) b64 1))"
             '(app) #rx"entry function not found")
(compile-err "(module (app) rt (entry main) (entry main) (define (main) b64 1))"
             '(app) #rx"multiple")
(void
 (compile-ok "(module (app) rt (define (first) b64 1) (define (second) b64 2))"))
(compile-err "(module (app) rt (define (b64 g) 1))" '(app) #rx"entry")

;; entry forms are validated in every module, not only the entry module
(compile-err
 "(module (lib) rt (entry a b) (define (b64 f) 1) (provide f))
  (module (app) rt (require (lib)) (define (main) b64 f) (entry main))"
 '(app) #rx"entry form must be")
(compile-err
 "(module (lib) rt (entry f) (entry f) (define (b64 f) 1) (provide f))
  (module (app) rt (require (lib)) (define (main) b64 f) (entry main))"
 '(app) #rx"multiple.*entry")

;; ---------------------------------------------------------------------------
;; 3. type syntax

;; all legal scalar/compound type spellings
(void
 (compile-ok
  "(module (app) rt
     (struct S ((b64 x)))
     (define (f0 (b8 a) (b16 b) (b32 c) (b64 d)) b64 0)
     (define (f1 (s8 a) (s16 b) (s32 c) (s64 d)) s64 0)
     (define (f2 (bool a) (addr b) ((ptr S) c)) bool #t)
     (define (f3 ((array b8 4) a)) (ptr b8)
       (bitcast (ptr b8) (addr-of (index-ref a 0))))
     (define (f4 ((lambda-ptr (b64) void) cb)) void (lambda-ptr-call cb 1))
     (define (f5) (lambda-ptr () never) (while #t (begin)))
     (define (main) b64 1)
     (entry main))"))

;; void/never are return-only, not storable
(compile-err (fn-mod "(let (((void x) (begin))) 1)") '(app) #rx"store")
(compile-err (fn-mod "(let (((never x) (while #t (begin)))) 1)") '(app) #rx"store")
(compile-err "(module (app) rt (define (f ((array void 2) a)) b64 1) (define (main) b64 1) (entry main))"
             '(app) #rx"store")
(compile-err "(module (app) rt (define (f ((lambda-ptr (void) b64) cb)) b64 1) (define (main) b64 1) (entry main))"
             '(app) #rx"store")
(void
 (compile-ok
  "(module (app) rt
     (define (loop) never (while #t (begin)))
     (define (main) b64 (if #f (loop) 1))
     (entry main))"))

;; rejected type names and malformed type forms
(for ([bad '("val" "char" "string" "bytes" "vector" "bytevector" "float")])
  (compile-err (fn-mod (format "(let (((~a x) 1)) 1)" bad)) '(app)))
(compile-err "(module (app) rt (struct S ((b64 x))) (define (main) (struct S) 1) (entry main))"
             '(app))
(compile-err (fn-mod "(let ((((array b64 0) a) (make-zero (array b64 0)))) 1)")
             '(app) #rx"array")
(compile-err (fn-mod "(let ((((array b64 n) a) 1)) 1)") '(app))
(compile-err "(module (app) rt (define (f ((unknown-type) x)) b64 1) (define (main) b64 1) (entry main))"
             '(app) #rx"unsupported rt type|unknown rt type")
(compile-err (fn-mod "(let (((lambda-ptr (b64) void) p) (ptr-null)) 1)") '(app))

;; empty struct and natural layout
(define p-empty
  (compile-ok
   "(module (app) rt
      (struct E ())
      (define (main) b64 (+ (sizeof E) (alignof E)))
      (entry main))"))
(define m-empty (vector-ref (rt-program-modules p-empty) 0))
(define f-empty (vector-ref (rt-module-functions m-empty) 0))
(define body-empty (rt-function-body f-empty))
(check-true (rt-block? body-empty))

;; explicit-align struct positive and negative validation
(void
 (compile-ok
  "(module (app) rt
     (struct L (align 8) ((b8 flag) (b64 val) (b64 tail)))
     (define (main) b64 (+ (sizeof L) (alignof L) (offsetof L val)))
     (entry main))")
 ;; explicit align participates in struct size/alignment and supports empty fields
 (compile-ok
  "(module (app) rt
     (struct L (align 16) ((b8 flag) (b64 val) (b64 tail)))
     (struct E (align 16) ())
     (define (main) b64 (+ (sizeof L) (alignof L) (sizeof E) (alignof E)))
     (entry main))")
 ;; unnamed padding items use ordinary types and are not fields
 (compile-ok
  "(module (app) rt
     (struct H ((b8 flag) ((array b8 7)) (b64 val)))
     (struct P ((b8 flag) ((ptr void)) (b64 val)))
     (define (main) b64 (+ (sizeof H) (offsetof H val) (sizeof P)))
     (entry main))"))
(compile-err (mod "(struct L (align 3) ((b64 x)))")
             '(app) #rx"power of two")
(compile-err (mod "(struct L (align 0) ((b64 x)))")
             '(app) #rx"positive integer")
(compile-err (mod "(struct L (align -1) ((b64 x)))")
             '(app) #rx"positive integer")
(compile-err (mod "(struct L (align 4) ((b64 x)))")
             '(app) #rx"smaller than field max align")
;; the old separate layout form and per-field offsets are rejected
(compile-err (mod "(layout-struct L (size 8) (align 8) ((b64 x 0)))")
             '(app) #rx"unsupported")
(compile-err (mod "(struct S (size 8) ((b64 x)))") '(app) #rx"align clause")
(compile-err (mod "(struct S (align 8) (size 8) ((b64 x)))")
             '(app) #rx"struct must be")
(compile-err (mod "(struct S ((b64 x 0)))") '(app) #rx"struct item must be")
(compile-err (mod "(struct S ((nope)))") '(app) #rx"unknown rt type")
(compile-err (mod "(struct S ((void)))") '(app) #rx"cannot store a value")
(compile-err (mod "(struct S ((b8 1)))") '(app) #rx"field name must be an identifier")
(compile-err (mod "(struct S ((b64 x) (b64 x)))") '(app) #rx"duplicate")
(compile-err (mod "(struct S ((b64 x) (S y)))") '(app) #rx"recursive")
(void (compile-ok (mod "(struct Node ((b64 v) ((ptr Node) next)))")))
;; forward struct reference in field types
(void
 (compile-ok
  "(module (app) rt
     (struct A ((B b) (b64 x)))
     (struct B ((b64 y)))
     (define (main) b64 (sizeof A))
     (entry main))"))

;; ---------------------------------------------------------------------------
;; 4. declarations and bindings

;; functions and globals
(void
 (compile-ok
  "(module (app) rt
     (define (b64 g0))
     (define (b64 g1) 0)
     (define (b64 g2) (+ 1 2))
     (define (zero) void (begin))
     (define (id (b64 x)) b64 x)
     (define (main) b64 (+ g0 g1 g2 (id 1)))
     (entry main))"))

(compile-err "(module (app) rt (define (f (b64 x) (b64 x)) b64 x) (define (main) b64 1) (entry main))"
             '(app) #rx"duplicate")
(compile-err "(module (app) rt (define (f) b64) (define (main) b64 1) (entry main))"
             '(app) #rx"body")
(compile-err "(module (app) rt (define (f) b64 (begin)) (define (main) b64 1) (entry main))"
             '(app) #rx"type")
(compile-err (mod "(define (b64 g) 1) (define (b64 g) 2)") '(app) #rx"duplicate")
(compile-err (mod "(define (void g) (begin))") '(app) #rx"store")
(compile-err (mod "(define (b64 g) #t)") '(app) #rx"type")
(compile-err (mod "(define (b64 g) later)") '(app) #rx"unbound")
(void
 (compile-ok
  "(module (app) rt
     (define (b64 g) later)
     (define (b64 later) 9)
     (define (main) b64 g)
     (entry main))"))

;; let (sequential) and block define-var (letrec)
(void
 (compile-ok
  "(module (app) rt
     (define (main) b64
       (let (((b64 x) 1) ((b64 y) x))
         (let (((b64 x) y))
           (begin
             (define (b64 a) 2)
             (define (b64 b) (+ a 3))
             (+ x b)))))
     (entry main))"))

(compile-err (fn-mod "(let (((b64 x) y) ((b64 y) 2)) x)") '(app) #rx"unbound")
(compile-err (fn-mod "(let (((b64 x) x)) x)") '(app) #rx"unbound")
(compile-err (fn-mod "(let (((b64 x) 1) ((b64 x) 2)) x)") '(app) #rx"duplicate")
(compile-err (fn-mod "(let () )") '(app) #rx"body")
(compile-err (fn-mod "(begin (define (b64 x) 1) (define (b64 x) 2) x)")
             '(app) #rx"duplicate")
(compile-err (fn-mod "(begin (define (f (b64 x)) b64 x) 1)")
             '(app) #rx"block define|functions")
(compile-err (fn-mod "(begin (define (b64 x) #t) x)") '(app) #rx"type")
(void (compile-ok (fn-mod "(begin (define (b64 x)) x)")))

;; lambda-ptr declarations and calls
(void
 (compile-ok
  "(module (app) rt
     (lambda-ptr later-ptr target)
     (define (target (b64 x)) b64 (+ x 1))
     (lambda-ptr ptr target)
     (define (apply-ptr ((lambda-ptr (b64) b64) p) (b64 x)) b64
       (lambda-ptr-call p x))
     (define (main) b64 (lambda-ptr-call ptr (apply-ptr later-ptr 2)))
     (entry main))"))

(compile-err (mod "(lambda-ptr p nope)") '(app) #rx"target")
(compile-err (mod "(define (f (b64 x)) b64 x) (lambda-ptr p f) (define (g (b64 x)) b64 (p x))")
             '(app) #rx"call target|not a function")
(compile-err (mod "(define (b64 g) 1) (define (main2) b64 (lambda-ptr-ref g))")
             '(app) #rx"lambda-ptr-ref")
(compile-err (mod "(define (f (b64 x)) b64 x) (define (g (s64 x)) b64 (lambda-ptr-call (lambda-ptr-ref f) x))")
             '(app) #rx"lambda-ptr")
;; function value is not first-class
(compile-err (mod "(define (f (b64 x)) b64 x) (define (main2) b64 f)")
             '(app) #rx"first-class")
(compile-err (mod "(define (f (b64 x)) b64 x) (define (main2) b64 (let (((b64 y) f)) y))")
             '(app) #rx"first-class")

;; cond reserved keywords cannot be used as rt value binding names
(compile-err (fn-mod "(let (((b64 else) 1)) else)") '(app) #rx"reserved")
(compile-err (fn-mod "(let (((b64 =>) 1)) =>)") '(app) #rx"reserved")
(compile-err (fn-mod "(begin (define (b64 else) 1) else)") '(app) #rx"reserved")
(compile-err (mod "(define (f (b64 =>)) b64 =>)") '(app) #rx"reserved")
(compile-err (mod "(define (b64 else) 1)") '(app) #rx"reserved")
(compile-err (mod "(define (else) b64 1)") '(app) #rx"reserved")

;; ---------------------------------------------------------------------------
;; 5. core expressions and control

;; integer ivar unification / default / range checks
(void
 (compile-ok
  "(module (app) rt
     (define (s8 min8) -128)
     (define (b8 maxb8) 255)
     (define (s64 s64val) 123)
     (define (b64 defaulted) 123)
     (define (b64 big) #xffffffffffffffff)
     (define (main) b64
       (+ (sext b64 min8) (zext b64 maxb8) defaulted))
     (entry main))"))
(compile-err "(module (app) rt (define (f) s8 128) (define (main) s64 1) (entry main))"
             '(app) #rx"out of range")
(compile-err "(module (app) rt (define (f) s8 -129) (define (main) s64 1) (entry main))"
             '(app) #rx"out of range")
(compile-err "(module (app) rt (define (f) b8 -1) (define (main) s64 1) (entry main))"
             '(app) #rx"out of range")
(compile-err "(module (app) rt (define (f) b64 18446744073709551616) (define (main) s64 1) (entry main))"
             '(app) #rx"out of range")

;; if shapes and joins
(void
 (compile-ok
  "(module (app) rt
     (define (f (bool b)) b64 (if b (return 1) 2))
     (define (g (bool b)) b64 (if b (return 1) (return 2)))
     (define (h (bool b)) b64 (if b 1 (if b 2 3)))
     (define (main) b64 (+ (f #t) (g #f) (h #t)))
     (entry main))"))
(compile-err (fn-mod "(if #t 1)") '(app))
(compile-err (fn-mod "(if #t 1 2 3)") '(app))
(compile-err (fn-mod "(if 1 2 3)") '(app) #rx"bool")
(compile-err (fn-mod "(if #t (begin) 1)") '(app) #rx"void")
(compile-err (fn-mod "(if #t 1 (begin))") '(app) #rx"void")

;; when/while surface
(void
 (compile-ok
  "(module (app) rt
     (define (f (bool b)) void
       (begin
         (when b (set! b #f))
         (unless b (begin))
         (when #f (return))))
     (define (main) b64
       (begin
         (when (= 1 1) (begin))
         (while #f (begin))
         (if #f (while #t (begin)) 1)))
     (entry main))"))
(compile-err (fn-mod "(when 1 (begin))") '(app) #rx"bool")
(compile-err (fn-mod "(while 0 (begin))") '(app) #rx"bool")
(void (compile-ok (fn-mod "(while #t (begin))")))
(compile-err (fn-mod "(while #f (return 1))") '(app) #rx"type")

;; when propagates never for literal #t body / never test
(void
 (compile-ok
  "(module (app) rt
     (define (main) b64 (when #t (return 1)))
     (entry main))"))
(void
 (compile-ok
  "(module (app) rt
     (define (spin) never (while #t (begin)))
     (define (main) b64 (when (spin) 1))
     (entry main))"))

;; return and never paths
(void
 (compile-ok
  "(module (app) rt
     (define (v) void (return))
     (define (n) never (while #t (begin)))
     (define (main) b64
       (begin
         (if (= 1 1) (return (if #f (n) 3)) 4)))
     (entry main))"))
(compile-err (fn-mod "(return)") '(app) #rx"void")
(compile-err (fn-mod "(return 1)" 'void) '(app) #rx"void")
(compile-err (fn-mod "(return #t)") '(app) #rx"type")

;; set! syntax and place only
(void
 (compile-ok
  "(module (app) rt
     (struct S ((b64 a)))
     (define (b64 g) 0)
     (define (main) b64
       (let (((b64 x) 1)
             ((S s) (make S (a 2)))
             (((array b64 2) a) (array-of b64 1 2))
             (((ptr b64) p) (addr-of x)))
         (begin
           (set! x 3)
           (set! g x)
           (set! (field-ref s a) 4)
           (set! (index-ref a 0) 5)
           (set! (deref p) 6)
           (set! (deref raw b64 (ptr-null)) 0)
           x)))
     (entry main))"))
(compile-err (fn-mod "(set! 1 2)") '(app) #rx"place")
(compile-err (fn-mod "(let (((b64 x) 1)) (set! x #t))") '(app) #rx"type")
(compile-err (fn-mod "(let (((b64 x) 1)) (set! (field-ref x a) 1))")
             '(app) #rx"struct")
(compile-err (fn-mod "(set! x 1)") '(app))

;; ---------------------------------------------------------------------------
;; 6. places / aggregates

(void
 (compile-ok
  "(module (app) rt
     (struct A ((b64 x) ((array b64 2) ys)))
     (struct B ((b64 x)))
     (define (main) b64
       (let (((A a) (make A (x 1) (ys (array-of b64 2 3))))
             ((B b) (make B (x 4))))
         (+ (field-ref a x)
            (index-ref (field-ref a ys) 1)
            (field-ref b x))))
     (entry main))"))
(compile-err (mod "(struct S ((b64 x))) (define (main2) b64 (let ((((ptr S) p) (bitcast (ptr S) (ptr-null)))) (field-ref p x)))")
             '(app) #rx"struct place")
(compile-err (mod "(struct S ((b64 x))) (define (main2) b64 (let (((S s) (make S (x 1)))) (field-ref s nope)))")
             '(app) #rx"no field")
(compile-err (mod "(define (main2) b64 (let ((((array b64 2) a) (array-of b64 1 2)) ((s64 i) 0)) (index-ref a i)))")
             '(app) #rx"b64")
(compile-err (mod "(define (main2) b64 (let (((addr p) (ptr-null))) (deref p)))")
             '(app) #rx"ptr")
(compile-err (mod "(define (main2) b64 (let (((addr p) (ptr-null))) (deref raw void p)))")
             '(app) #rx"store|void")
(void
 (compile-ok
  "(module (app) rt
     (define (main) b64
       (let (((addr p) (ptr-null))
             (((ptr b64) q) (bitcast (ptr b64) p)))
         (let (((b64 x) (deref raw b64 p)))
           (+ x (load b64 p 0) (load b64 q 0)))))
     (entry main))"))

;; addr-of only on places
(void
 (compile-ok
  "(module (app) rt
     (struct S ((b64 x)))
     (define (b64 g) 0)
     (define (main) b64
       (let (((S s) (make S (x 1)))
             (((array b64 2) a) (array-of b64 1 2))
             (((ptr b64) p) (bitcast (ptr b64) (ptr-null))))
         (let ((((ptr S) ps) (addr-of s))
               (((ptr b64) pa) (addr-of (index-ref a 0)))
               (((ptr b64) pg) (addr-of g))
               (((ptr b64) pd) (addr-of (deref p))))
           (+ (field-ref (deref ps) x) (load b64 pa 0) (load b64 pg 0)
              (load b64 pd 0)))))
     (entry main))"))
(compile-err (fn-mod "(addr-of 1)") '(app) #rx"place")
(compile-err (fn-mod "(addr-of (begin))") '(app) #rx"place")

;; make / make-zero / array-of
(void
 (compile-ok
  "(module (app) rt
     (struct S ((b8 a) (b64 b)))
     (define (main) b64
       (let (((S s) (make S (a 1) (b 2)))
             ((S z) (make-zero S))
             (((array S 2) arr) (array-of S s z))
             (((array b8 1) one) (array-of b8 1)))
         (+ (zext b64 (field-ref s a))
            (field-ref (index-ref arr 1) b)
            (zext b64 (index-ref one 0)))))
     (entry main))"))
(compile-err (mod "(struct S ((b64 a) (b64 b))) (define (main2) S (make S (a 1)))")
             '(app) #rx"missing")
(compile-err (mod "(struct S ((b64 a) (b64 b))) (define (main2) S (make S (a 1) (a 2) (b 3)))")
             '(app) #rx"duplicate")
(compile-err (mod "(struct S ((b64 a))) (define (main2) S (make S (b 1)))")
             '(app) #rx"no field")
(compile-err (mod "(struct S ((b64 a))) (define (main2) b64 (let (((S s) (make S (a #t)))) (field-ref s a)))")
             '(app) #rx"type")
(compile-err (fn-mod "(make-zero b64)") '(app) #rx"struct or array")
(compile-err (fn-mod "(array-of b64)") '(app) #rx"at least one")
(compile-err (fn-mod "(array-of b64 1 #t)") '(app) #rx"type")
(compile-err (fn-mod "(array-of void (begin))") '(app) #rx"store")
(compile-err (mod "(struct S ((b64 x))) (struct T ((b64 x))) (define (main2) b64 (let (((S s) (make S (x 1))) ((T t) (make T (x 2)))) (set! t s) 1))")
             '(app) #rx"type")

;; ---------------------------------------------------------------------------
;; 7. casts, pointers, memory, queries

(void
 (compile-ok
  "(module (app) rt
     (struct S ((b64 x)))
     (define (f (b64 p)) b64
       (let (((b8 t) (truncate b8 p))
             ((b8 t2) (truncate b8 t))
             ((b16 z) (zext b16 t))
             ((s16 s) (sext s16 (truncate s8 -1)))
             ((s32 s2) (sext s32 s))
             ((b8 boolbyte) (bitcast b8 #t))
             ((b32 i32) (bitcast b32 (truncate s32 p)))
             ((addr a) (ptr-null))
             (((ptr b64) q) (bitcast (ptr b64) a))
             (((ptr S) r) (bitcast (ptr S) q)))
         (+ (if (ptr-null? a) 1 0)
            (if (ptr-null? q) 1 0)
            (if (ptr-null? r) 1 0)
            (zext b64 t2))))
     (define (main) b64
       (+ (f 1) (sizeof S) (alignof S) (offsetof S x)
          (array-bytes (array b64 3))))
     (entry main))"))

(compile-err (fn-mod "(truncate b64 (truncate s32 1))") '(app) #rx"width")
(compile-err (fn-mod "(truncate s32 1)") '(app) #rx"type")
(compile-err (fn-mod "(zext b8 (truncate b8 1))") '(app) #rx"wider")
(compile-err (fn-mod "(zext b16 (truncate s8 1))") '(app) #rx"b")
(compile-err (fn-mod "(sext b16 (truncate b8 1))") '(app) #rx"s")
(compile-err (fn-mod "(sext b8 (truncate b8 1))") '(app) #rx"wider")
(compile-err (fn-mod "(bitcast bool (truncate b8 1))") '(app) #rx"disallowed")
(compile-err (fn-mod "(bitcast b16 #t)") '(app) #rx"bitcast|unsupported")
(compile-err (fn-mod "(let (((addr a) (ptr-null))) (bitcast b32 a))") '(app) #rx"size|type")
(compile-err (fn-mod "(let ((((array b64 1) a) (array-of b64 1))) (bitcast (array b64 1) a))")
             '(app) #rx"scalar|type")

;; pointer primitives
(void
 (compile-ok
  "(module (app) rt
     (struct S ((b64 x)))
     (define (main) b64
       (let (((addr a) (ptr-null))
             (((ptr S) p) (bitcast (ptr S) a))
             (((ptr S) q) (ptr-add p 16))
             (((ptr S) r) (ptr-sub q 8))
             ((b64 d) (truncate b64 (ptr-diff r p)))
             ((bool z) (ptr-null? a)))
         (+ d (if z 1 0) (sizeof S))))
     (entry main))"))
(compile-err (fn-mod "(ptr-null? 1)") '(app) #rx"addr")
(compile-err (fn-mod "(ptr-add 1 0)") '(app) #rx"addr")
(compile-err (fn-mod "(ptr-add (ptr-null) #t)") '(app) #rx"b64")
(compile-err (fn-mod "(let (((addr a) (ptr-null)) (((ptr b64) p) (bitcast (ptr b64) a))) (ptr-diff a p))")
             '(app) #rx"identical")

;; (ptr void) is a legal opaque pointer; deref/read/store of void is illegal
(void
 (compile-ok
  "(module (app) rt
     (struct Holder (((ptr void) p)))
     (define (f ((ptr void) p)) (ptr void) (ptr-add p 8))
     (define (main) b64
       (let ((((ptr void) p) (bitcast (ptr void) (ptr-null))))
         (let ((((ptr b64) q) (bitcast (ptr b64) p)))
           (+ (sizeof (ptr void))
              (sizeof Holder)
              (truncate b64 (ptr-diff p p))
              (if (ptr-null? p) 1 0)))))
     (entry main))"))
(compile-err
 "(module (app) rt
    (define (main) b64
      (let ((((ptr void) p) (bitcast (ptr void) (ptr-null))))
        (deref p)))
    (entry main))"
 '(app) #rx"void|store")
(compile-err
 "(module (app) rt
    (define (main) b64
      (let ((((ptr void) p) (bitcast (ptr void) (ptr-null))))
        (addr-of (deref p))))
    (entry main))"
 '(app) #rx"void|store")

;; load/store rules
(void
 (compile-ok
  "(module (app) rt
     (define (main) b64
       (let (((addr a) (ptr-null))
             (((ptr b64) p) (bitcast (ptr b64) a))
             ((b64 off) 0))
         (begin
           (store b64 a off (load b64 p off))
           (store (ptr b64) a 0 p)
           (load (ptr b64) a 0)
           (if (load bool a 0) 1 0))))
     (entry main))"))
(compile-err (fn-mod "(let (((addr a) (ptr-null))) (load (array b64 2) a 0))")
             '(app) #rx"scalar")
(compile-err (fn-mod "(let (((addr a) (ptr-null))) (load b64 a #t))")
             '(app) #rx"b64")
(compile-err (fn-mod "(let (((addr a) (ptr-null)) (((ptr s64) p) (bitcast (ptr s64) a))) (load b64 p 0))")
             '(app) #rx"pointee")
(compile-err (fn-mod "(let (((addr a) (ptr-null))) (store b64 a 0 #t))")
             '(app) #rx"type")
(compile-err (fn-mod "(let (((addr a) (ptr-null))) (load b64 a))")
             '(app))

;; compile-time queries
(compile-err (fn-mod "(offsetof b64 x)") '(app) #rx"struct")
(compile-err (mod "(struct S ((b64 x))) (define (main2) b64 (offsetof S nope))")
             '(app) #rx"no field")
(compile-err (fn-mod "(array-bytes b64)") '(app) #rx"array")
(compile-err (fn-mod "(sizeof)") '(app))

;; ---------------------------------------------------------------------------
;; 8. arithmetic, bit, comparison and boolean primitives

(void
 (compile-ok
  "(module (app) rt
     (define (main) b64
       (let (((b64 x) 7)
             ((b64 y) 3)
             ((bool b) #t)
             ((bool c) #f))
         (begin
           (+ x y 1)
           (- x y 1)
           (* x y 2)
           (/ x y)
           (rem x y)
           (band x y)
           (bor x y)
           (bxor x y)
           (neg x)
           (bnot x)
           (shl x y)
           (shr x y)
           (sar x y)
           (= x y)
           (= x y x)
           (!= x y)
           (< x y x)
           (<= x y)
           (> x y)
           (>= x y)
           (land b c)
           (lor b c)
           (lnot b)
           (+ x (if (= x y) 1 0)
              (if (land b c) 1 0)
              (if (< x y) 1 0)))))
     (entry main))"))

(compile-err (fn-mod "(+ 1)") '(app))
(compile-err (fn-mod "(neg)") '(app))
(compile-err (fn-mod "(shl (truncate b64 1))") '(app))
(compile-err (fn-mod "(shl (truncate b8 1) (truncate b64 1))") '(app))
(compile-err (fn-mod "(= (truncate b64 1) (truncate b32 1))") '(app))
(compile-err (fn-mod "(< #t #f)") '(app) #rx"integer")
(compile-err (fn-mod "(= #t #t)") '(app) #rx"integer")
(compile-err (fn-mod "(land #t 1)") '(app) #rx"bool")
(compile-err (fn-mod "(lnot 1)") '(app) #rx"bool")
(compile-err (fn-mod "(+ 1 #t)") '(app))
;; and/or are default-syntax short-circuit macros, not core primitives
(compile-err (fn-mod "(and #t 1)") '(app) #rx"bool")
(compile-err (fn-mod "(or 1 #f)") '(app) #rx"bool")
;; constant division by zero is rejected when reached during lowering
(full-err (fn-mod "(/ 4 0)") '(app) #rx"zero|div")

;; ---------------------------------------------------------------------------
;; 9. inline asm surface + backend analysis rules

;; valid asm with all binding kinds/effects/fixed alias/structured load/store
(void
 (full-ok
  "(module (app) rt
     (define (b64 g) 5)
     (define (main) b64
       (let (((b64 x) 0)
             ((b64 y) 0)
             (((ptr b64) p) (addr-of y)))
         (begin
           (asm
             (bind ((in x a)
                    (out x o)
                    (inout g r)
                    (in p q)
                    (temp t (b64))))
             (effects :memory-write :trap)
             (fixed-reg t x5)
             (add t a 1)
             (add o t 0)
             (addi r r 1)
             (store 8 q 0 t)
             (ecall))
           x)))
     (entry main))"))

;; parser/check-level asm shape errors
(compile-err (fn-mod "(asm (bind ((temp t (b64) extra))) (effects) (addi t zero 0))")
             '(app) #rx"temp")
(compile-err (fn-mod "(asm (bind ((in nope a))) (effects))")
             '(app) #rx"unbound")
(compile-err (fn-mod "(asm (bind ((temp t (b64)) (temp t (b64)))) (effects))")
             '(app) #rx"duplicate")
(compile-err (fn-mod "(asm (bind ((temp t (b64)))) (effects :nope))")
             '(app) #rx"unknown asm effect")
(compile-err (fn-mod "(asm (bind ((temp t (b64)))) (fixed-reg t 5) (effects))")
             '(app) #rx"register|preg|identifier")
(compile-err (fn-mod "(asm (bind ((temp t (b64)))) (fixed-reg t) (effects))")
             '(app))
(compile-err (fn-mod "(asm (bind ((temp t (b64)))) (effects) (fixed-reg t x0))")
             '(app) #rx"x0|zero")
(compile-err (fn-mod "(let (((b64 x) 1)) (asm (bind ((in x a))) (effects) (fixed-reg x x5) (addi a zero 0)) 1)")
             '(app) #rx"temp")
(compile-err (fn-mod "(let (((b64 x) 1)) (asm (bind ((in x a) (temp t (b64)))) (effects) (fixed-reg t x5) (fixed-reg t x6) (addi t a 0)) 1)")
             '(app) #rx"duplicate")
(compile-err "(module (app) rt (struct S ((b64 a))) (define (main) b64 (let (((S s) (make S (a 1)))) (asm (bind ((in s a))) (effects) (addi a zero 0)) 1)) (entry main))"
             '(app) #rx"scalar|register")
(full-err (fn-mod "(let (((b64 x) 1) (((ptr b64) p) (addr-of x))) (asm (bind ((in x a))) (effects) (addi a a 0)) 1)")
          '(app) #rx"slot|aggregate|address-taken")

;; backend asm analysis: control flow, physical registers, effects, direction
(full-err (fn-mod "(let (((b64 x) 1)) (asm (bind ((inout x a))) (effects) (j 4)))")
          '(app) #rx"forbidden")
(full-err (fn-mod "(let (((b64 x) 1)) (asm (bind ((inout x a))) (effects) (ret)))")
          '(app) #rx"forbidden")
(full-err (fn-mod "(let (((b64 x) 1)) (asm (bind ((inout x a))) (effects) (la a 0)))")
          '(app) #rx"forbidden")
(full-err (fn-mod "(let (((b64 x) 1)) (asm (bind ((inout x a))) (effects) (addi a x5 0)))")
          '(app) #rx"physical register")
(full-err (fn-mod "(let (((b64 x) 1)) (asm (bind ((inout x a))) (effects) (bogus a a)) x)")
          '(app) #rx"bogus|instruction|opcode|operand")
(full-err (fn-mod "(let (((addr p) (ptr-null)) ((b64 v) 0)) (asm (bind ((in p a) (out v b))) (effects) (load 8 a 0 b)) v)")
          '(app) #rx"memory-read")
(full-err (fn-mod "(let (((addr p) (ptr-null)) ((b64 v) 0)) (asm (bind ((in p a) (out v b))) (effects :memory-read) (load 3 a 0 b)) v)")
          '(app) #rx"width")
(full-err (fn-mod "(let (((addr p) (ptr-null)) ((b8 v) 0)) (asm (bind ((in p a) (out v b))) (effects :memory-read) (load 8 a 0 b)) v)" 'b8)
          '(app) #rx"type size|width")
(full-err (fn-mod "(let (((addr p) (ptr-null)) ((b8 v) 1)) (asm (bind ((in p a) (in v b))) (effects :memory-write) (store 8 a 0 b)) v)" 'b8)
          '(app) #rx"type size|width")
(full-err (fn-mod "(let (((b64 v) 0)) (asm (bind ((out v b) (temp t (b64)))) (effects) (addi b t 0) (addi t zero 1)) v)")
          '(app) #rx"read before")
(full-err (fn-mod "(let (((b64 v) 0)) (asm (bind ((inout v b))) (effects) (addi b zero 1)) v)")
          '(app) #rx"never read|not read")
(full-err (fn-mod "(let (((b64 v) 0)) (asm (bind ((in v a))) (effects) (addi a zero 0)) v)")
          '(app) #rx"written")
(full-err (fn-mod "(let (((b64 v) 0)) (asm (bind ((out v b) (temp t (b64)))) (effects) (addi t zero 1) (addi b b 0)) v)")
          '(app) #rx"read before")

;; ---------------------------------------------------------------------------
;; 10. default syntax macros: cond / unless

(void
 (compile-ok
  "(module (app) rt
     (define (recv (bool b)) b64 (if b 1 0))
     (lambda-ptr rp recv)
     (define (main) b64
       (cond
         [(= 1 2) 100]
         [(= 3 3) => rp]
         [else 0]))
     (entry main))"))

;; test-only clause has bool result
(void
 (compile-ok
  "(module (app) rt
     (define (main) bool
       (cond
         [(= 1 2) #f]
         [(= 2 2)]
         [else #f]))
     (entry main))"))

(void (compile-ok (fn-mod "(cond)" 'void)))
(void (compile-ok (fn-mod "(cond [#t 1] [else 2])")))
(void
 (compile-ok
  "(module (app) rt
     (define (main) b64
       (cond
         [(= 1 2) 0]
         [(begin (when #t (begin)) (= 1 1)) 1]
         [else 2]))
     (entry main))"))

(compile-err (fn-mod "(cond [else 1] [#t 2])") '(app) #rx"else")
(compile-err (fn-mod "(cond [else])") '(app) #rx"else")
(compile-err (fn-mod "(cond [#t =>])") '(app) #rx"=>")
(compile-err (fn-mod "(cond [#t => (begin) (begin)])") '(app) #rx"=>")
(compile-err (fn-mod "(cond [#t => 1] [else 0])") '(app) #rx"lambda-ptr")
(compile-err (fn-mod "(cond [1 2] [else 3])") '(app) #rx"bool")
(compile-err (fn-mod "(cond [1])") '(app) #rx"bool")
(compile-err (fn-mod "(cond [(nope)] [else 0])") '(app) #rx"unbound|void")
(compile-err (fn-mod "(cond 1)") '(app))
(compile-err (fn-mod "(cond [#t 1])") '(app) #rx"join|void")

;; unless desugars to when/lnot
(void
 (compile-ok
  "(module (app) rt
     (define (main) b64
       (let (((b64 x) 0))
         (begin
           (unless #f (set! x 1))
           (unless #t (set! x 2))
           x)))
     (entry main))"))
(compile-err (fn-mod "(unless 1 (begin))") '(app) #rx"bool")

;; default syntax injection can be disabled by passing no default paths
(let-values ([(p d)
              (compile-rt-source/diags
               "(module (app) rt (define (main) b64 (cond [#t 1] [else 2])) (entry main))"
               '<no-default> #:entry '(app) #:default-paths '())])
  (check-false p)
  (check-true (pair? d)))

(let-values ([(p d)
              (compile-rt-source/diags
               "(module (app) rt (define (main) b64 (let ((((ptr b64) p) (bitcast (ptr b64) (ptr-null)))) (ptr-field p x))) (entry main))"
               '<no-default> #:entry '(app) #:default-paths '())])
  (check-false p)
  (check-true (pair? d)))

;; ---------------------------------------------------------------------------
;; 11. convenience macros: pointer/place/address shorthands + letrec

(void
 (compile-ok
  #<<RTConveniencePlace
(module (app) rt
  (struct Box ((s64 v) ((array s64 2) xs)))
  (define (main) s64
    (let (((s64 x) 7)
          (((ptr s64) p1) (addr-of x))
          (((ptr (ptr s64)) pp) (addr-of p1))
          (((ptr (ptr s64)) nullpp) (null-ptr (ptr s64)))
          (((ptr s64) p1b) (addr->ptr s64 (ptr->addr p1)))
          ((Box b) (make Box (v 5) (xs (array-of s64 10 20))))
          (((ptr Box) pb) (addr-of b))
          (((ptr (ptr Box)) ppb) (addr-of pb))
          (((ptr s64) pv) (addr-field (deref (deref ppb)) v))
          (((ptr (array s64 2)) pxs) (addr-field (deref (deref ppb)) xs))
          (((ptr s64) px) (addr-index (field-ref (deref (deref ppb)) xs) 1)))
      (set! (deref (deref pp)) 15)
      (set-field! (deref (deref ppb)) v 5)
      (set-index! (field-ref (deref (deref ppb)) xs) 0 2)
      (+ (load s64 p1b 0)
         (ptr-field (deref ppb) v)
         (ptr-index pxs 0)
         (deref px)
         (load s64 pv 0)
         (if (ptr-null? nullpp) 0 100))))
  (entry main))
RTConveniencePlace
  ))

;; letrec: sequential init, shadowing and forward typing
(void
 (compile-ok
  #<<RTLetrec
(module (app) rt
  (define (main) s64
    (let (((s64 x) 100))
      (letrec (((s64 x) 1)
               ((s64 y) (+ x 2))
               ((s64 z) (+ y 3)))
        (+ x y z))))
  (entry main))
RTLetrec
  ))

(void
 (compile-ok
  "(module (app) rt
     (define (main) s64
       (letrec (((s64 a) (+ b 1))
                ((s64 b) 41))
         a))
     (entry main))"))

;; convenience macro hygiene: pattern-variable-like user names do not capture
(void
 (compile-ok
  "(module (app) rt
     (struct S ((s64 v)))
     (define (main) s64
       (let (((S place) (make S (v 3)))
             (((ptr S) p) (addr-of place))
             ((s64 f) 1)
             ((s64 ty) 2))
         (set-field! (deref p) v (+ f ty))
         (+ (ptr-field p v) f)))
     (entry main))"))

;; macro negative examples
(compile-err (fn-mod "(ptr-field 1 x)") '(app) #rx"deref|ptr|place")
(compile-err "(module (app) rt (define (main) b64 (let ((((ptr s64) p) (bitcast (ptr s64) (ptr-null)))) (ptr-index p 0))) (entry main))"
             '(app) #rx"array|index")
(compile-err (fn-mod "(addr-field 1 x)") '(app) #rx"place")
(compile-err (fn-mod "(set-field! (begin) x 1)") '(app) #rx"place")
(compile-err (fn-mod "(null-ptr Nope)") '(app) #rx"unknown rt type")
(compile-err (fn-mod "(ptr->addr #t)") '(app) #rx"bitcast|equal|size")
(compile-err (fn-mod "(addr->ptr s64 #t)") '(app) #rx"bitcast|equal|size")
(compile-err (fn-mod "(letrec (((s64 x) 1)))") '(app))
(compile-err (fn-mod "(letrec (((s64 x) 1) ((s64 x) 2)) x)") '(app) #rx"duplicate")
(compile-err (fn-mod "(letrec (((s64 x)) 1) x)") '(app))

;; short-circuit boolean macros: all arities and bool operand rules
(void (compile-ok (fn-mod "(and)" 'bool)))
(void (compile-ok (fn-mod "(or)" 'bool)))
(void (compile-ok (fn-mod "(and #t)" 'bool)))
(void (compile-ok (fn-mod "(or #f)" 'bool)))
(void (compile-ok (fn-mod "(and #t #t #f)" 'bool)))
(void (compile-ok (fn-mod "(or #f #f #t)" 'bool)))
(compile-err (fn-mod "(and #t (begin))") '(app) #rx"bool")
(compile-err (fn-mod "(or #f (begin))") '(app) #rx"bool")
(compile-err (fn-mod "(and 1)") '(app) #rx"bool")

;; counting loop macros: typed loop variable, single eval of bounds, hygiene
(void
 (compile-ok
  #<<RTCountLoops
(module (app) rt
  (define (main) s64
    (let (((s64 acc) 0)
          ((s64 limit-v) 5)
          ((s64 start-v) 2))
      (begin
        (dotimes ((s64 i) limit-v)
          (set! acc (+ acc i)))
        (for-range ((s64 j) start-v limit-v)
          (set! acc (+ acc j)))
        (dotimes ((b64 k) 3) (begin))
        acc)))
  (entry main))
RTCountLoops
  ))

;; empty body is allowed (result void)
(void (compile-ok (fn-mod "(dotimes ((s64 i) 3))" 'void)))
(void (compile-ok (fn-mod "(for-range ((s64 i) 0 3))" 'void)))

(compile-err (fn-mod "(dotimes ((s64 i) #t) (begin))" 'void) '(app) #rx"type")
(compile-err (fn-mod "(dotimes ((bool i) 3) (begin))" 'void) '(app) #rx"type|integer|bool")
(compile-err (fn-mod "(for-range ((s64 i) 0 #t) (begin))" 'void) '(app) #rx"type")
(compile-err (fn-mod "(dotimes (s64 i 3) (begin))" 'void) '(app))
(compile-err (fn-mod "(for-range ((s64 i) 0) (begin))" 'void) '(app))
(compile-err (fn-mod "(dotimes ((s64 i) 3 4) (begin))" 'void) '(app))

(printf "tests/lang/rt-syntax-individual: ok\n")
