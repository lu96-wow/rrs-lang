#lang racket/base

;; rt frontend/module/type tests (no QEMU required).

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/set
         "../../frontend/reader.rkt"
         "../../macro/expand-program.rkt"
         "../../macro/model.rkt"
         "../../lang/rt/frontend.rkt"
         "../../lang/rt/types.rkt"
         "../../common/diagnostics.rkt"
         "../../backend/rv64/mir.rkt")

(define (rt-program-from-source src)
  (define forms (read-program-string src '<test>))
  (define mp (expand-program forms))
  (parse-rt-program (macro-program-modules mp) #f))

(define (compile-ok src)
  (rt-program-from-source src))

(define (check-reject src rx)
  (define err
    (with-handlers ([exn? (lambda (e) (exn-message e))])
      (rt-program-from-source src)
      #f))
  (check-not-false err (format "expected rejection matching ~a, got none" rx))
  (check-true (regexp-match? rx err)
              (format "expected ~a, got: ~a" rx err)))

(define (all-exprs e)
  (let loop ([e e] [acc '()])
    (define own (cons e acc))
    (cond
      [(rt-prim? e)
       (for/fold ([acc own]) ([a (in-vector (rt-prim-args e))])
         (loop a acc))]
      [(rt-call? e)
       (for/fold ([acc own]) ([a (in-vector (rt-call-args e))])
         (loop a acc))]
      [(rt-if? e)
       (loop (rt-if-alt e) (loop (rt-if-then e) (loop (rt-if-test e) own)))]
      [(rt-when? e)
       (for/fold ([acc (loop (rt-when-test e) own)])
                 ([x (in-vector (rt-when-body e))])
         (loop x acc))]
      [(rt-while? e)
       (for/fold ([acc (loop (rt-while-test e) own)])
                 ([x (in-vector (rt-while-body e))])
         (loop x acc))]
      [(rt-vector? e)
       (for/fold ([acc own]) ([x (in-vector (rt-vector-exprs e))])
         (loop x acc))]
      [(rt-begin? e)
       (for/fold ([acc own]) ([x (in-vector (rt-begin-exprs e))]) (loop x acc))]
      [(rt-let? e)
       (define acc1
         (for/fold ([acc own]) ([b (in-vector (rt-let-bindings e))])
           (loop (rt-let-binding-init b) acc)))
       (for/fold ([acc acc1]) ([x (in-vector (rt-let-body e))]) (loop x acc))]
      [(rt-set!? e) (loop (rt-set!-rhs e) own)]
      [(rt-global-set!? e) (loop (rt-global-set!-rhs e) own)]
      [(rt-return? e)
       (if (rt-return-value e) (loop (rt-return-value e) own) own)]
      [else own])))

(define (program-prims p)
  (for*/list ([f (in-vector (rt-program-functions p))]
              [e (in-vector (rt-function-body f))]
              [x (in-list (all-exprs e))]
              #:when (rt-prim? x))
    x))



;; ---------------------------------------------------------------------------
;; char/string/bytes/vector literal normalization + typing

(define (all-program-exprs p)
  (for*/list ([f (in-vector (rt-program-functions p))]
              [e (in-vector (rt-function-body f))]
              [x (in-list (all-exprs e))]
              #:when #t)
    x))

(define char-a
  (rt-program-from-source
   "(module (app) rt
      (define (main) char (return #\\A))
      (provide main))"))
(check-not-false
 (ormap (lambda (e) (and (rt-char? e) (= (rt-char-code e) 65)))
        (all-program-exprs char-a)))

(define char-space
  (rt-program-from-source
   "(module (app) rt
      (define (main) char (return #\\space))
      (provide main))"))
(check-not-false
 (ormap (lambda (e) (and (rt-char? e) (= (rt-char-code e) 32)))
        (all-program-exprs char-space)))

(define char-hex
  (rt-program-from-source
   "(module (app) rt
      (define (main) char (return #\\x41))
      (provide main))"))
(check-not-false
 (ormap (lambda (e) (and (rt-char? e) (= (rt-char-code e) 65)))
        (all-program-exprs char-hex)))

(check-reject
 "(module (app) rt
    (define (main) char (return #\\x110000))
    (provide main))"
 #rx"Unicode scalar")

(define string-hi
  (rt-program-from-source
   "(module (app) rt
      (define (main) string (return \"hi\"))
      (provide main))"))
(check-not-false
 (ormap (lambda (e) (and (rt-string? e) (bytes=? (rt-string-bytes e) #"hi")))
        (all-program-exprs string-hi)))

(check-reject
 "(module (app) rt
    (define (main) s64 (return \"hi\"))
    (provide main))"
 #rx"has type string, expected s64")

(define bytes-lit
  (rt-program-from-source
   "(module (app) rt
      (define (main) bytes (return #u8(1 2 255)))
      (provide main))"))
(check-not-false
 (ormap (lambda (e) (and (rt-bytes? e)
                         (bytes=? (rt-bytes-bytes e) (bytes 1 2 255))))
        (all-program-exprs bytes-lit)))

(define string-eq
  (rt-program-from-source
   "(module (app) rt
      (define (main) bool (return (= \"a\" \"b\")))
      (provide main))"))
(check-not-false
 (ormap (lambda (e) (and (rt-prim? e)
                         (eq? (rt-prim-op e) '=)
                         (eq? (rt-prim-type e) 'string)))
        (all-program-exprs string-eq)))

(define vector-lit
  (rt-program-from-source
   "(module (app) rt
      (define (main) (vector s8 3) (return #(1 2 3)))
      (provide main))"))
(define vector-node
  (for/first ([e (in-list (all-program-exprs vector-lit))] #:when (rt-vector? e)) e))
(check-not-false vector-node)
(check-equal? (rt-vector-type vector-node) (vector-type 's8 3))
(check-equal? (map rt-int-type (vector->list (rt-vector-exprs vector-node)))
              '(s8 s8 s8))

(check-reject
 "(module (app) rt
    (define (main) (vector s8 2) (return #(1 2 3)))
    (provide main))"
 #rx"vector s8 2")

(check-reject
 "(module (app) rt
    (define (main) (vector s8 2) (return #(1 #t)))
    (provide main))"
 #rx"incompatible types")

(check-reject
 "(module (app) rt
    (define (main) (vector s8 1) (return #()))
    (provide main))"
 #rx"at least one element")

;; local bindings use dense resolved ids and lexical shadowing keeps distinct ids
(define shadowed
  (rt-program-from-source
   "(module (app) rt
      (define (main (s64 x)) s64
        (let (((s64 x) (+ x 1)))
          (return x)))
      (provide main))"))
(define shadowed-main (vector-ref (rt-program-functions shadowed) 0))
(check-equal? (rt-param-id (vector-ref (rt-function-params shadowed-main) 0)) 0)
(define shadowed-vars
  (for*/list ([e (in-vector (rt-function-body shadowed-main))]
              [x (in-list (all-exprs e))]
              #:when (rt-var? x))
    x))
(check-equal? (sort (map rt-var-id shadowed-vars) <) '(0 1))
(check-equal? (map rt-var-name shadowed-vars) '(x x))
(define shadowed-let
  (for*/first ([e (in-vector (rt-function-body shadowed-main))]
               [x (in-list (all-exprs e))]
               #:when (rt-let? x))
    x))
(check-equal? (rt-let-binding-id (vector-ref (rt-let-bindings shadowed-let) 0)) 1)


;; frontend passes return structured diagnostics without throwing out of the pass
(define bad-forms
  (read-program-string
   "(module (app) rt
      (define (main) s64
        (let (((s64 x) 1) ((b64 y) 2)) (return (+ x y))))
      (provide main))"
   '<test>))
(define bad-macro-program (expand-program bad-forms))
(define-values (bad-typed bad-diags)
  (parse-rt-program/diags (macro-program-modules bad-macro-program) #f))
(check-false bad-typed)
(check-equal? (length bad-diags) 1)
(check-true (regexp-match? #rx"mismatched integer types"
                           (diagnostic-msg (car bad-diags))))

;; ---------------------------------------------------------------------------
;; typed primitive annotations + no implicit conversion

(define typed-s64
  (rt-program-from-source
   "(module (app) rt
      (define (main) s64
        (let (((s64 x) 10))
          (if (< (+ x 1) 20) (return (/ x 2)) (return 0))))
      (provide main))"))
(define s64-prims (program-prims typed-s64))
(check-not-false (ormap (lambda (p) (and (eq? (rt-prim-op p) '+) (eq? (rt-prim-type p) 's64))) s64-prims))
(check-not-false (ormap (lambda (p) (and (eq? (rt-prim-op p) '<) (eq? (rt-prim-type p) 's64))) s64-prims))
(check-not-false (ormap (lambda (p) (and (eq? (rt-prim-op p) '/) (eq? (rt-prim-type p) 's64))) s64-prims))

(define typed-b64
  (rt-program-from-source
   "(module (app) rt
      (define (main) s64
        (let (((b64 x) 10))
          (if (< (+ x 1) 20) (return 1) (return 2))))
      (provide main))"))
(define b64-prims (program-prims typed-b64))
(check-not-false (ormap (lambda (p) (and (eq? (rt-prim-op p) '+) (eq? (rt-prim-type p) 'b64))) b64-prims))
(check-not-false (ormap (lambda (p) (and (eq? (rt-prim-op p) '<) (eq? (rt-prim-type p) 'b64))) b64-prims))

;; concrete s64/b64 never convert
(check-reject
 "(module (app) rt
    (define (main) s64
      (let (((s64 x) 1) ((b64 y) 2)) (return (+ x y))))
    (provide main))"
 #rx"mismatched integer types")

(check-reject
 "(module (app) rt
    (define (f (s64 x)) s64 (return x))
    (define (main) s64
      (let (((b64 y) 2)) (return (f y))))
    (provide main f))"
 #rx"argument to .*f has type b64, expected s64")

(check-reject
 "(module (app) rt
    (define (main) s64
      (let (((b64 x) 2)) (return x)))
    (provide main))"
 #rx"return has type b64, expected s64")

(check-reject
 "(module (app) rt
    (define (main) s64
      (let (((s64 x) 1) ((b64 y) 2)) (set! x y) (return x)))
    (provide main))"
 #rx"set! of x has type b64, expected s64")

;; concrete types are required for primitive operands in context
(check-reject
 "(module (app) rt
    (define (main) s64
      (let (((s64 x) 1) ((b64 y) 2)) (return (shl x y))))
    (provide main))"
 #rx"mismatched integer types")

;; literal-only context is fixed by the expected type
(define literal-b64
  (rt-program-from-source
   "(module (app) rt
      (define (main) s64
        (let (((b64 x) (/ 1 2))) (if (< x 1) (return 1) (return 2))))
      (provide main))"))
(check-not-false
 (ormap (lambda (p) (and (eq? (rt-prim-op p) '/) (eq? (rt-prim-type p) 'b64)))
        (program-prims literal-b64)))

;; nested literal-only primitive inherits sibling concrete type hint
(define nested-b64
  (rt-program-from-source
   "(module (app) rt
      (define (main) s64
        (let (((b64 x) 7))
          (return (if (< (+ 1 2) x) 1 2))))
      (provide main))"))
(check-not-false
 (ormap (lambda (p) (and (eq? (rt-prim-op p) '+) (eq? (rt-prim-type p) 'b64)))
        (program-prims nested-b64)))

;; forward name resolution is allowed for globals (init remains sequential)
(check-true
 (rt-program?
  (rt-program-from-source
   "(module (app) rt
      (define (s64 g1) (+ g2 1))
      (define (s64 g2) 5)
      (define (main) s64 (return g1))
      (provide main))")))

;; duplicate parameters are diagnosed
(check-reject
 "(module (app) rt
    (define (main (s64 x) (s64 x)) s64 (return x))
    (provide main))"
 #rx"duplicate rt parameter")


;; ---------------------------------------------------------------------------
;; full scalar/compound type surface + literal range checking

;; all integer widths and scalars parse/check in declarations
(check-true
 (rt-program?
  (rt-program-from-source
   "(module (app) rt
      (define (f8 (s8 x)) s8 (return (+ x 1)))
      (define (u8 (b8 x)) b8 (return (+ x 1)))
      (define (f16 (s16 x)) s16 (return (+ x 1)))
      (define (u16 (b16 x)) b16 (return (+ x 1)))
      (define (f32 (s32 x)) s32 (return (+ x 1)))
      (define (u32 (b32 x)) b32 (return (+ x 1)))
      (define (f64 (s64 x)) s64 (return (+ x 1)))
      (define (u64 (b64 x)) b64 (return (+ x 1)))
      (define (c (char x)) char (return x))
      (define (b (bool x)) bool (return x))
      (define (a (addr x)) addr (return x))
      (define (v (val x)) val (return x))
      (define (st (string x)) string (return x))
      (define (bs (bytes x)) bytes (return x))
      (define (main) s64 (return 0))
      (provide main))")))

;; compound type syntax (ptr/array/vector/lambda-ptr/struct)
(check-true
 (rt-program?
  (rt-program-from-source
   "(module (app) rt
      (define (pid ((ptr s64) p)) (ptr s64) (return p))
      (define (aid ((array s64 4) a)) (array s64 4) (return a))
      (define (vid ((vector b8 8) v)) (vector b8 8) (return v))
      (define (fid ((lambda-ptr (s64) s64) f)) (lambda-ptr (s64) s64) (return f))
      (define (sid ((struct Point) p)) (struct Point) (return p))
      (define (main) s64 (return 0))
      (provide main))")))

;; implicit ptr/addr conversion is rejected
(check-reject
 "(module (app) rt
    (define (bad (addr p)) (ptr s64) (return p))
    (define (main) s64 (return 0))
    (provide main))"
 #rx"has type addr, expected")

;; mixed scalar widths do not implicitly convert
(check-reject
 "(module (app) rt
    (define (bad (s8 x) (s16 y)) s8 (return (+ x y)))
    (define (main) s64 (return 0))
    (provide main))"
 #rx"mismatched integer types: s8 and s16")

;; integer literal range is checked after contextual type resolution
(check-true
 (rt-program?
  (rt-program-from-source
   "(module (app) rt
      (define (main) s64
        (let (((s8 a) -128) ((b8 b) 255)
              ((s16 c) -32768) ((b16 d) 65535)
              ((s64 e) 9223372036854775807)
              ((b64 f) 18446744073709551615))
          (return 0)))
      (provide main))")))

(check-reject
 "(module (app) rt
    (define (main) s64 (let (((s8 x) 128)) (return 0))) (provide main))"
 #rx"out of range for s8")

(check-reject
 "(module (app) rt
    (define (main) s64 (let (((b8 x) -1)) (return 0))) (provide main))"
 #rx"out of range for b8")

(check-reject
 "(module (app) rt
    (define (main) s64 (let (((s64 x) 9223372036854775808)) (return 0)))
    (provide main))"
 #rx"out of range for s64")

(check-reject
 "(module (app) rt
    (define (main) s64 (let (((b64 x) 18446744073709551616)) (return 0)))
    (provide main))"
 #rx"out of range for b64")

;; ---------------------------------------------------------------------------
;; module binding identity, private names, require/provide projection

(define multi
  (rt-program-from-source
   "(module (a) rt
      (define (helper (s64 x)) s64 (return (+ x 1)))
      (define (fa) s64 (return (helper 10)))
      (provide fa))
    (module (bb) rt
      (define (helper (s64 x)) s64 (return (+ x 100)))
      (define (fb) s64 (return (helper 10)))
      (provide fb))
    (module (app) rt
      (require (a) (bb))
      (define (main) s64 (return (+ (fa) (fb))))
      (provide main))"))
(define multi-names
  (map rt-function-name (vector->list (rt-program-functions multi))))
(check-equal? (length multi-names) (length (remove-duplicates multi-names)))
(check-not-false (member 'a__helper multi-names))
(check-not-false (member 'bb__helper multi-names))
(check-equal? (rt-program-entry multi) 'app__main)

;; rename-out is resolved to the provider's unique binding id.
(define renamed
  (rt-program-from-source
   "(module (base) rt
      (define (f) s64 (return 7))
      (provide (rename-out [f g])))
    (module (app) rt
      (require (base))
      (define (main) s64 (return (g)))
      (provide main))"))
(define renamed-calls
  (for*/list ([f (in-vector (rt-program-functions renamed))]
              [e (in-vector (rt-function-body f))]
              [x (in-list (all-exprs e))]
              #:when (rt-call? x))
    (rt-call-callee x)))
(check-not-false (member 'base__f renamed-calls))

;; require projection: rename-in / prefix-in / only-in / except-in.
(define projected
  (rt-program-from-source
   "(module (base) rt
      (define (f) s64 (return 1))
      (define (g) s64 (return 2))
      (define (h) s64 (return 3))
      (provide f g h))
    (module (app) rt
      (require (rename-in (base) [f f2])
               (only-in (base) g)
               (prefix-in p- (only-in (base) h)))
      (define (main) s64 (return (+ (+ (f2) (g)) (p-h))))
      (provide main))"))
(define projected-calls
  (for*/list ([f (in-vector (rt-program-functions projected))]
              [e (in-vector (rt-function-body f))]
              [x (in-list (all-exprs e))]
              #:when (rt-call? x))
    (rt-call-callee x)))
(check-not-false (member 'base__f projected-calls))
(check-not-false (member 'base__g projected-calls))
(check-not-false (member 'base__h projected-calls))

;; provide projection: all-defined-out / prefix-out / except-out.
(define projected-provide
  (rt-program-from-source
   "(module (base) rt
      (define (f) s64 (return 1))
      (define (g) s64 (return 2))
      (provide (prefix-out p- (all-defined-out))))
    (module (app) rt
      (require (base))
      (define (main) s64 (return (+ (p-f) (p-g))))
      (provide main))"))
(define pp-calls
  (for*/list ([f (in-vector (rt-program-functions projected-provide))]
              [e (in-vector (rt-function-body f))]
              [x (in-list (all-exprs e))]
              #:when (rt-call? x))
    (rt-call-callee x)))
(check-not-false (member 'base__f pp-calls))
(check-not-false (member 'base__g pp-calls))

;; unsupported/invalid protocol specs are diagnosed, not silently ignored.
(check-exn exn:fail?
           (lambda ()
             (rt-program-from-source
              "(module (base) rt (define (f) s64 (return 1)) (provide f))
               (module (app) rt (require (only-in (base) nope))
                 (define (main) s64 (return 0)) (provide main))")))

;; rt values reject a require of an unknown module.
(check-reject
 "(module (app) rt (require (missing))
    (define (main) s64 (return 0)) (provide main))"
 #rx"unknown (rt )?module")

(printf "tests/lang/rt-frontend: ok\n")
