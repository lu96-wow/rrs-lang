#lang racket/base

;; RT syntax conformance (compile/negative) checks.
;;
;; This suite is grammar-oriented: positive fixtures exercise complete entry
;; modules through the full rt pipeline (reader -> macro -> declare/parse/
;; check/storage/lower -> backend -> image), and negative cases cover every
;; syntax group's rejection rules.  Runtime output for the positive fixtures is
;; verified by `syntax-qemu-test.rkt` in the qemu-syntax group.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/list
         racket/path
         racket/runtime-path
         racket/string
         "../../compiler/common/api.rkt"
         "../../compiler/common/diagnostic.rkt"
         "../../compiler/common/error.rkt"
         "../../compiler/core/api.rkt"
         "../../compiler/driver/driver.rkt")

(define-runtime-path here ".")

(define positive-entry-files
  '("positive/control/01-control.rt"
    "positive/control/02-let-scope.rt"
    "positive/control/03-cond.rt"
    "positive/control/04-asm.rt"
    "positive/control/04-asm-vars.rt"
    "positive/control/05-macros.rt"
    "positive/control/06-modules/app.rt"
    "positive/control/07-protocol/app.rt"
    "positive/control/08-asm-effects-result.rt"
    "positive/control/09-macro-const.rt"
    "positive/data/01-reader.rt"
    "positive/data/02-types-decls.rt"
    "positive/data/03-primitives.rt"
    "positive/data/04-aggregates.rt"
    "positive/data/05-nested-aggregates.rt"
    "positive/data/06-arrays.rt"
    "positive/data/07-pointers.rt"
    "positive/data/08-values-misc.rt"
    "positive/data/09-literal-edges.rt"
    "positive/data/10-type-forms.rt"))

(define (failure-text e)
  (define ds (exn->diagnostics e))
  (string-join
   (for/list ([d (in-list ds)])
     (format "~a: ~a" (diagnostic-who d) (diagnostic-msg d)))
   "\n"))

(define (check-negative thunk label expected)
  (define rx (if (regexp? expected) expected (regexp-quote expected)))
  (with-handlers
      ([exn:fail?
        (lambda (e)
          (define text (failure-text e))
          (unless (regexp-match? rx text)
            (error 'rt-syntax-negative
                   "~a: expected diagnostic ~s, got:\n~a"
                   label expected text)))])
    (thunk)
    (error 'rt-syntax-negative
           "~a: expected compile failure matching ~s" label expected)))

;; ---------------------------------------------------------------------------
;; positive fixtures: full compile must succeed and produce a valid image

(for ([rel (in-list positive-entry-files)])
  (define p (build-path here rel))
  (check-true (file-exists? p) (format "missing fixture ~a" rel))
  (define c (compile-rt-file p))
  (check-true (> (bytes-length (image->bytes (compilation-image c))) 0)
              (format "~a produced an empty image" rel)))

;; ---------------------------------------------------------------------------
;; migrated negative fixtures: each .rt has a matching .error substring

(define migrated-negative-dir (build-path here "negative"))
(for ([p (in-list (sort (filter (lambda (x)
                                  (regexp-match? #rx"[.]rt$" (path->string x)))
                                (directory-list migrated-negative-dir))
                        string<?
                        #:key path->string))])
  (define rt-path (build-path migrated-negative-dir p))
  (define err-path (path-replace-extension rt-path ".error"))
  (define expected (string-trim (file->string err-path)))
  (check-negative (lambda () (compile-rt-file rt-path))
                  (format "negative fixture ~a" p)
                  expected))

;; ---------------------------------------------------------------------------
;; grammar-item negative matrix (grouped by syntax chapter)

(define (src body)
  (string-append "(module m rt\n" body "\n"
                 "  (define (main) void (return)))"))

(define negative-cases
  (list
   ;; reader / literals
   (list "reader/quote" #rx"quote/quasiquote"
         "(module m rt (define (main) void '() (return)))")
   (list "reader/quasiquote" #rx"quote/quasiquote"
         "(module m rt (define (main) void `x (return)))")
   (list "reader/mismatched-bracket" #rx"mismatched closing bracket"
         "(module m rt (define (main) void (if [= 1 1] (return) (return))))")
   (list "reader/unterminated-block" #rx"unterminated block comment"
         "(module m rt #| open")
   (list "reader/unterminated-list" #rx"unterminated list"
         "(module m rt (define (main) void (return))")
   (list "reader/non-integer-number" #rx"only fixnum integer literals"
         "(module m rt (define (x s64) 1.5) (define (main) void (return)))")
   (list "reader/byte-element" #rx"bytevector element"
         "(module m rt (define (x bytes) #u8(256)) (define (main) void (return)))")
   (list "reader/unknown-char-name" #rx"unknown character name"
         "(module m rt (define (pick) char #\\wow) (define (main) void (return)))")
   (list "reader/char-surrogate" #rx"invalid character code point"
         "(module m rt (define (pick) char #\\xD800) (define (main) void (return)))")
   (list "reader/invalid-utf8-string" #rx"invalid UTF-8 string literal"
         "(module m rt (define (pick) string (#%string 255)) (define (main) void (return)))")

   ;; declarations / names / modules
   (list "decl/internal-define-var" #rx"internal form"
         "(module m rt (define-var (s64 x) 1) (define (main) void (return)))")
   (list "decl/internal-define-fun" #rx"internal form"
         "(module m rt (define-fun (f ((s64 x))) s64 (return x)) (define (main) void (return)))")
   (list "decl/module-expression" #rx"unsupported module-level form"
         "(module m rt 1 (define (main) void (return)))")
   (list "decl/lambda-expression" #rx"definition not allowed here"
         "(module m rt (define (main) void (let (((s64 x) (lambda ((s64 y)) s64 (return y)))) (return))))")
   (list "decl/unbound-variable" #rx"unbound variable: missing"
         "(module m rt (define (main) void (let (((s64 x) missing)) (return))))")
   (list "decl/let-self" #rx"unbound variable: x"
         "(module m rt (define (main) void (let (((s64 x) x)) (return))))")
   (list "decl/duplicate-local" #rx"duplicate local name"
         "(module m rt (define (f (s64 x) (s64 x)) s64 (return x)) (define (main) void (return)))")
   (list "decl/block-function-define" #rx"bad block define"
         "(module m rt (define (main) void (begin (define (f (s64 x)) s64 (return x)) (return))))")
   (list "decl/duplicate-type" #rx"duplicate type binding"
         "(module m rt (struct S ((x s64))) (struct S ((y s64))) (define (main) void (return)))")
   (list "decl/reserved-type-name" #rx"reserved #% identifier cannot be bound"
         "(module m rt (struct #%S ((x s64))) (define (main) void (return)))")

   ;; types / layouts / aggregates
   (list "types/unknown-type" #rx"unknown type: Missing"
         "(module m rt (define (f (Missing x)) void (return)) (define (main) void (return)))")
   (list "types/recursive-struct" #rx"unresolved or recursive type"
         "(module m rt (struct Node ((next Node))) (define (main) void (return)))")
   (list "types/val-array-element" #rx"val cannot be a struct field"
         "(module m rt (define (f) void (let ((((array val 1) a) (make-zero (array val 1)))) (return))) (define (main) void (return)))")
   (list "types/layout-misaligned" #rx"layout field offset is not aligned"
         "(module m rt (layout-struct L (size 16) (align 8) ((x s64 4))) (define (main) void (return)))")
   (list "types/layout-overlap" #rx"layout-struct fields overlap"
         "(module m rt (layout-struct L (size 16) (align 8) ((x s64 0) (y s64 0))) (define (main) void (return)))")
   (list "types/layout-size" #rx"invalid layout-struct size/align/fields"
         "(module m rt (layout-struct L (size 4) (align 8) ((x s64 0))) (define (main) void (return)))")
   (list "types/array-bad-length" #rx"length must be a literal nonnegative integer"
         "(module m rt (define (f) void (let ((((array s64 -1) a) (make-zero (array s64 -1)))) (return))) (define (main) void (return)))")
   (list "types/make-zero-scalar" #rx"make-zero needs aggregate type"
         "(module m rt (define (f) void (let (((s64 z) (make-zero s64))) (return))) (define (main) void (return)))")
   (list "types/make-unknown-field" #rx"unknown struct field in make"
         "(module m rt (struct S ((x s64))) (define (f) S (return (make S (y 1)))) (define (main) void (return)))")
   (list "types/make-duplicate-field" #rx"duplicate field in make"
         "(module m rt (struct S ((x s64))) (define (f) S (return (make S (x 1) (x 2)))) (define (main) void (return)))")
   (list "types/aggregate-assign-mismatch" #rx"aggregate assignment requires identical types"
         "(module m rt (struct A ((x s64))) (struct B ((x s64))) (define (f) void (let (((A a) (make-zero A)) ((B b) (make-zero B))) (set! a b) (return))) (define (main) void (return)))")
   (list "types/array-element-mismatch" #rx"type mismatch"
         "(module m rt (define (f) void (let ((((array s64 2) a) (array-of s64 1 #t))) (return))) (define (main) void (return)))")
   (list "types/vector-element-mismatch" #rx"type mismatch"
         "(module m rt (define (f) void (let ((((vector s64 2) v) #(1 #t))) (return))) (define (main) void (return)))")
   (list "types/make-missing-field-inline" #rx"make is missing a field"
         "(module m rt (struct S ((x s64) (y s64))) (define (f) S (return (make S (x 1)))) (define (main) void (return)))")

   ;; control / let / cond
   (list "control/while-test" #rx"expected bool"
         "(module m rt (define (main) void (while 1 (return)) (return)))")
   (list "control/when-test" #rx"expected bool"
         "(module m rt (define (main) void (when 1 (return)) (return)))")
   (list "control/if-branch-mismatch" #rx"if branches have incompatible types"
         "(module m rt (define (f) void (let (((s64 x) (if #t (let (((s64 y) 1)) y) #t))) (return))) (define (main) void (return)))")
   (list "control/void-return-value" #rx"void function cannot return a value"
         "(module m rt (define (f) void (return 1)) (define (main) void (return)))")
   (list "control/nonvoid-missing-return" #rx"non-void function must return a value"
         "(module m rt (define (f) s64 (return)) (define (main) void (return)))")
   (list "control/return-mismatch" #rx"type mismatch"
         "(module m rt (define (f) s64 (return #t)) (define (main) void (return)))")
   (list "control/cond-else-arrow" #rx"cannot use `=>`"
         "(module m rt (define (main) void (put (cond [else => f])) (return)) (define (f (bool x)) s64 (return 1)) (define (put (s64 x)) void (return)))")
   (list "control/cond-else-empty" #rx"missing expressions in `else`"
         "(module m rt (define (main) void (put (cond [else])) (return)) (define (put (s64 x)) void (return)))")
   (list "control/cond-arrow-shape" #rx"`=>` clause must be"
         "(module m rt (define (main) void (put (cond [#t => f 1])) (return)) (define (f (bool x)) s64 (return 1)) (define (put (s64 x)) void (return)))")
   (list "control/cond-test-not-bool" #rx"expected bool"
         "(module m rt (define (main) void (put (cond [1 2])) (return)) (define (put (s64 x)) void (return)))")
   (list "control/cond-malformed-clause" #rx"clause is not a test-value pair"
         "(module m rt (define (main) void (put (cond 1)) (return)) (define (put (s64 x)) void (return)))")

   ;; primitives / conversions / values
   (list "expr/mixed-width-arith" #rx"operand 2 has type s64, expected b32"
         "(module m rt (define (f) s64 (let (((b32 x) 1) ((s64 y) 2)) (return (+ x y)))) (define (main) void (return)))")
   (list "expr/compare-string-bytes" #rx"operand 2 has type bytes, expected string"
         "(module m rt (define (f) bool (return (= \"a\" #u8(1)))) (define (main) void (return)))")
   (list "expr/truncate-wider" #rx"truncate: target wider than source"
         "(module m rt (define (f) s64 (let (((b8 x) 1)) (return (truncate s64 x)))) (define (main) void (return)))")
   (list "expr/zext-signed" #rx"zext: source must be unsigned/char"
         "(module m rt (define (f) s64 (let (((s8 x) 1)) (return (zext s64 x)))) (define (main) void (return)))")
   (list "expr/sext-unsigned" #rx"sext: source must be signed"
         "(module m rt (define (f) s64 (let (((b8 x) 1)) (return (sext s64 x)))) (define (main) void (return)))")
   (list "expr/bitcast-width" #rx"bitcast: widths must match"
         "(module m rt (define (f) s32 (let (((s64 x) 1)) (return (bitcast s32 x)))) (define (main) void (return)))")
   (list "expr/ptr-add-non-address" #rx"expected address"
         "(module m rt (define (f) addr (return (ptr-add 1 2))) (define (main) void (return)))")
   (list "expr/foreign-non-val" #rx"type mismatch"
         "(module m rt (define (f) bool (return (foreign? 1))) (define (main) void (return)))")
   (list "expr/value-tag-non-val" #rx"type mismatch"
         "(module m rt (define (f) b8 (return (value-tag 1))) (define (main) void (return)))")
   (list "expr/object-as-layout-non-address" #rx"expected address"
         "(module m rt (define (f) addr (return (object-as-layout 1 s64))) (define (main) void (return)))")
   (list "expr/prim-arity" #rx"expects 1 argument"
         "(module m rt (define (f) s64 (return (neg 1 2))) (define (main) void (return)))")

   ;; places / pointers / memory
   (list "places/field-base-pointer" #rx"field-ref base must be struct"
         "(module m rt (struct S ((x s64))) (define (f ((ptr S) p)) s64 (return (field-ref p x))) (define (main) void (return)))")
   (list "places/index-base-struct" #rx"index-ref base must be array/vector"
         "(module m rt (struct S ((x s64))) (define (f (S s)) s64 (return (index-ref s 0))) (define (main) void (return)))")
   (list "places/deref-non-pointer" #rx"deref base must be typed pointer"
         "(module m rt (define (f (s64 x)) s64 (return (deref x))) (define (main) void (return)))")
   (list "places/set-rvalue" #rx"target must be a variable"
         "(module m rt (define (main) void (set! (+ 1 2) 3) (return)))")
   (list "places/store-type-mismatch" #rx"type mismatch"
         "(module m rt (define (main) void (store s64 (ptr-null) 0 #t) (return)))")
   (list "places/load-non-address" #rx"expected address"
         "(module m rt (define (f) s64 (return (load s64 #t 0))) (define (main) void (return)))")
   (list "places/get-addr-rvalue" #rx"target must be a variable"
         "(module m rt (define (main) void (let ((((ptr s64) p) (get-addr 1))) (return))))")
   (list "places/unknown-field" #rx"unknown struct field"
         "(module m rt (struct S ((x s64))) (define (f (S s)) s64 (return (field-ref s y))) (define (main) void (return)))")

   ;; inline asm
   (list "asm/effects-unknown" #rx"unknown asm effect"
         "(module m rt (define (main) void (asm (bind ((temp t (s64)))) (effects :trap) (li t 1)) (return)))")
   (list "asm/effects-memory-read-missing" #rx"asm effects do not cover"
         "(module m rt (define (main) void (asm (bind ((temp t (s64)) (temp a (s64)))) (effects) (li a #x10000000) (lb t a 0)) (return)))")
   (list "asm/forbidden-control" #rx"inline asm may not contain control flow"
         "(module m rt (define (main) void (asm (bind ((temp t (s64)))) (effects) (j label)) (return)))")
   (list "asm/physical-operand" #rx"inline asm raw operand uses a physical register"
         "(module m rt (define (main) void (asm (bind ((temp t (s64)))) (effects) (addi t x1 1)) (return)))")
   (list "asm/fixed-non-temp" #rx"fixed-reg is only allowed on temp"
         "(module m rt (define (main) void (let (((s64 x) 1)) (asm (bind ((inout x a))) (effects) (fixed-reg a x5) (addi a a 1)) (return))))")
   (list "asm/fixed-x0" #rx"needs a writable GPR"
         "(module m rt (define (main) void (asm (bind ((temp t (s64)))) (effects) (fixed-reg t x0) (li t 1)) (return)))")
   (list "asm/fixed-duplicate-preg" #rx"fixed-reg duplicates a physical register"
         "(module m rt (define (main) void (asm (bind ((temp t0 (s64)) (temp t1 (s64)))) (effects) (fixed-reg t0 x5) (fixed-reg t1 x5) (li t0 1) (li t1 2)) (return)))")
   (list "asm/name-physical" #rx"asm-name must not be a physical register"
         "(module m rt (define (main) void (asm (bind ((temp x5 (s64)))) (effects) (li x5 1)) (return)))")
   (list "asm/duplicate-name" #rx"asm bind duplicates an asm-name"
         "(module m rt (define (main) void (asm (bind ((temp t (s64)) (temp t (s64)))) (effects) (li t 1)) (return)))")
   (list "asm/in-written" #rx"asm in binding is written"
         "(module m rt (define (main) void (let (((s64 x) 1)) (asm (bind ((in x a))) (effects) (li a 2)) (return))))")
   (list "asm/out-unwritten" #rx"asm out binding is never written"
         "(module m rt (define (main) void (let (((s64 x) 1)) (asm (bind ((out x a))) (effects)) (return))))")
   (list "asm/temp-read-before-write" #rx"asm temp is read before it is defined"
         "(module m rt (define (main) void (asm (bind ((temp t (s64)))) (effects) (addi t t 1)) (return)))")
   (list "asm/bad-bind-mode" #rx"asm bind mode must be in/out/inout/temp"
         "(module m rt (define (main) void (let (((s64 x) 1)) (asm (bind ((bad x a))) (effects) (li a 1)) (return))))")

   ;; macros / phases
   (list "macro/phase-value-leak" #rx"unbound variable: n"
         "(module m rt (begin-for-syntax (define n 40)) (define (main) void (let (((s64 x) n)) (return))))")
   (list "macro/unbound-function" #rx"unknown function or primitive"
         "(module m rt (define (main) void (missing 1) (return)))")

   ;; modules / protocol
   (list "modules/import-conflict" #rx"conflicting value imports for dupx"
         "(module app rt (require dup1 dup2) (define (main) void (return)))\n(module dup1 rt (define (s64 dupx) 70) (provide (value dupx)))\n(module dup2 rt (define (s64 dupx) 71) (provide dupx))")
   (list "modules/missing-export" #rx"no such value export: missing"
         "(module app rt (require (only-in lib missing)) (define (main) void (return)))\n(module lib rt (define (s64 x) 1) (provide x))")
   (list "modules/provide-undefined" #rx"undefined export: missing"
         "(module m rt (provide missing) (define (main) void (return)))")
   (list "modules/private-access" #rx"unbound variable: private"
         "(module app rt (require lib) (define (main) void (let (((s64 x) private)) (return))))\n(module lib rt (define (s64 private) 1) (define (s64 public) 2) (provide public))")
   (list "modules/self-require" #rx"requires itself"
         "(module m rt (require m) (define (main) void (return)))")
   (list "modules/duplicate-module-path" #rx"duplicate module path"
         "(module m rt (define (main) void (return)))\n(module m rt (define (f) void (return)))")))

(for ([case (in-list negative-cases)])
  (define group (car case))
  (define rx (cadr case))
  (define source (caddr case))
  (check-negative (lambda () (compile-rt-source source (string->symbol group)))
                  group rx))

(printf "tests/rt/syntax: ok\n")
