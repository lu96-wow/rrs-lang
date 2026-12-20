#lang racket/base

;; Scheme lowering + scheme backend profile verification tests.
;;
;; Covers literals/control/let/lambda closures/static calls and L2 manifest
;; boundary-call generation, verified against the scheme profile.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../../rt/compiler/common/api.rkt"
         "../../../rt/compiler/common/diagnostic.rkt"
         "../../../rt/compiler/macro/api.rkt"
         "../../../rt/compiler/core/api.rkt"
         "../../compiler/reader.rkt"
         "../../compiler/frontend.rkt"
         "../../compiler/closure.rkt"
         "../../compiler/datum.rkt"
         "../../compiler/meta.rkt"
         "../../compiler/lower.rkt"
         "../../compiler/imports.rkt"
         "../../compiler/boundary/manifest.rkt"
         "../../compiler/backend/profile.rkt"
         "../../../rt/compiler/core/link-contract.rkt")

(define (analyze src mp #:boundaries [boundaries '()])
  (define world (make-scope-world))
  (define program
    (expand-program
     (read-program-string src mp #:module-path mp)
     #:scope-world world))
  (define mm (program-module program mp))
  (analyze-scheme-module mm
                         #:scope-world world
                         #:boundaries boundaries))

(define (check-lowered label src #:boundaries [boundaries '()] #:module [mp 'm])
  (define-values (analysis diags)
    (analyze src mp #:boundaries boundaries))
  (check-equal? diags '() (format "~a diagnostics" label))
  (check-not-false analysis (format "~a analysis" label))
  (define core (s-analysis-core analysis))
  (check-equal? (verify-core/profile scheme-profile core) '()
                (format "~a core verify" label))
  core)

;; literal main
(define c-lit
  (check-lowered 'lit "(module m scheme (define (main) 42) (provide main))"))
(check-equal? (map core-fun-label (core-module-funs c-lit)) '((m main)))
(define main-lit
  (findf (lambda (f) (equal? (core-fun-label f) '(m main)))
         (core-module-funs c-lit)))
(check-true (core-fun-scheme? main-lit))
(check-equal? (core-fun-ret main-lit) val-type)

;; if + let + immediate lambda application
(define c-let
  (check-lowered 'let
   "(module m scheme
      (define (main x) (let ((y (if x 1 2))) y))
      (provide main))"))
(check-equal? (map core-fun-label (core-module-funs c-let)) '((m main)))

;; arithmetic lowers through built-in boundary-call
(define c-arith
  (check-lowered 'arith
   "(module m scheme (define (main) (+ 1 2)) (provide main))"))
(define arith-insns
  (core-fun-instrs
   (findf (lambda (f) (equal? (core-fun-label f) '(m main)))
          (core-module-funs c-arith))))
;; check a real boundary call target label
(define boundary-calls
  (filter (lambda (i) (eq? (core-instr-op i) 'boundary-call))
          arith-insns))
(check-true (>= (length boundary-calls) 2))
(define bc-size (car boundary-calls))
(define bc-size-args (core-instr-args bc-size))
(check-true (core-operand-code? (list-ref bc-size-args 1)))
(check-equal? (core-operand-code-label (list-ref bc-size-args 1))
              '(scheme.numbers int-add-size))
(check-true (call-abi-sig? (list-ref bc-size-args 2)))
(check-equal? (list-ref bc-size-args 3) '(leaf))
(check-false (core-operand-imm-value (list-ref bc-size-args 4)))
(define bc-alloc
  (findf (lambda (i)
           (and (eq? (core-instr-op i) 'boundary-call)
                (equal? (core-operand-code-label
                         (list-ref (core-instr-args i) 1))
                        '(scheme.objects object-alloc))))
         arith-insns))
(check-not-false bc-alloc)
(define bc-alloc-args (core-instr-args bc-alloc))
(check-equal? (list-ref bc-alloc-args 3) '(may-gc?))
(check-equal? (core-operand-imm-value (list-ref bc-alloc-args 4)) 1)

;; Compiler-emitted fixnum fast paths: ordinary core IR guards/ops with no
;; boundary-call for strict fx* operations, and a guarded fast path ahead of
;; the existing helper slow path for generic integer arithmetic.
(define (main-fun label src)
  (define core (check-lowered label src))
  (findf (lambda (f) (equal? (core-fun-label f) '(m main)))
         (core-module-funs core)))

(define (main-instrs label src)
  (core-fun-instrs (main-fun label src)))

(define (has-binop? instrs op)
  (ormap (lambda (i)
           (and (eq? (core-instr-op i) 'binop)
                (eq? (list-ref (core-instr-args i) 0) op)))
         instrs))
(define (has-boundary-call? instrs)
  (ormap (lambda (i) (eq? (core-instr-op i) 'boundary-call)) instrs))

(define fx+-insns
  (main-instrs 'fx+
   "(module m scheme (define (main x y) (fx+ x y)) (provide main))"))
(check-false (has-boundary-call? fx+-insns))
(check-true (has-binop? fx+-insns 'add))
(check-true (has-binop? fx+-insns 'sar))
(check-true (ormap (lambda (i) (eq? (core-instr-op i) 'trap)) fx+-insns))

(define fx*-insns
  (main-instrs 'fx*
   "(module m scheme (define (main x y) (fx* x y)) (provide main))"))
(check-false (has-boundary-call? fx*-insns))
(check-true (has-binop? fx*-insns 'mul))
(check-true (has-binop? fx*-insns 'div))

(define fx=-insns
  (main-instrs 'fx=
   "(module m scheme (define (main x y) (fx= x y)) (provide main))"))
(check-false (has-boundary-call? fx=-insns))
(check-true (has-binop? fx=-insns 'and))

(define fixnump-insns
  (main-instrs 'fixnum?
   "(module m scheme (define (main x) (fixnum? x)) (provide main))"))
(check-false (has-boundary-call? fixnump-insns))

(define generic-add-main
  (main-fun 'generic-add
   "(module m scheme (define (main x y) (+ x y)) (provide main))"))
(define generic-add-insns (core-fun-instrs generic-add-main))
(check-true (has-binop? generic-add-insns 'add))
(check-true (has-boundary-call? generic-add-insns))
;; Fast and slow branches join through one result slot; the slow helper must
;; write that same slot instead of allocating a second merge temporary.
(check-true (ormap (lambda (sl) (eq? (core-slot-name sl) 'int-fast-result))
                   (core-fun-slots generic-add-main)))
(check-false (ormap (lambda (sl) (eq? (core-slot-name sl) 'int-result))
                    (core-fun-slots generic-add-main)))

;; Predicate fast paths also reuse one result slot for their slow helper.
(define zero-main
  (main-fun 'zero?
   "(module m scheme (define (main x) (zero? x)) (provide main))"))
(check-false (ormap (lambda (sl) (eq? (core-slot-name sl) 'rt-result))
                    (core-fun-slots zero-main)))
(define fixnump-main
  (main-fun 'fixnum?
   "(module m scheme (define (main x) (fixnum? x)) (provide main))"))
(check-equal? (map core-slot-name (core-fun-slots fixnump-main)) '("x"))

;; static call + closure
(define c-call
  (check-lowered 'call
   "(module m scheme
      (define (f x) x)
      (define (main) (f 9))
      (provide main f))"))
(check-equal? (map core-fun-label (core-module-funs c-call))
              '((m f) (m main)))
(define c-clos
  (check-lowered 'clos
   "(module m scheme
      (define (f x) (lambda (y) (+ x y)))
      (define (main) ((f 1) 2))
      (provide main f))"))
(check-equal? (map core-fun-label (core-module-funs c-clos))
              '((m f) (m main) (m f lambda 0)))

;; L2 manifest boundary entry projects through scheme imports, lowers with
;; fixnum conversion, explicit state-param and may-gc? flags.
(define bworld (make-scope-world))
(define bsrc
  "(module rt.demo scheme (define dummy 0))
   (module app scheme
     (require rt.demo)
     (define (main) (inc 41))
     (provide main))")
(define bprogram
  (expand-program
   (read-program-string bsrc 'app #:module-path 'app)
   #:scope-world bworld))
(define bmm (program-module bprogram 'app))
(define bmanifest
  (make-scheme-boundary-manifest
   (list (make-boundary-entry '(rt.demo inc) '(fixnum) 'fixnum 0 '(may-gc?)))))
(define-values (bimports bidiags)
  (project-scheme-imports bmm (hash) #:rt-providers (hash 'rt.demo bmanifest)))
(check-equal? bidiags '())
(define-values (banalysis bldiags)
  (analyze-scheme-module bmm
                         #:imports bimports
                         #:scope-world bworld
                         #:boundaries (scheme-boundary-manifest-entries bmanifest)))
(check-equal? bldiags '())
(define bcore (s-analysis-core banalysis))
(check-equal? (verify-core/profile scheme-profile bcore) '())
(define bmain
  (findf (lambda (f) (equal? (core-fun-label f) '(app main)))
         (core-module-funs bcore)))
(define bbc
  (findf (lambda (i) (eq? (core-instr-op i) 'boundary-call))
         (core-fun-instrs bmain)))
(check-not-false bbc)
(define bbc-args (core-instr-args bbc))
(check-equal? (core-operand-code-label (list-ref bbc-args 1)) '(rt.demo inc))
(check-equal? (list-ref bbc-args 3) '(may-gc?))
(check-equal? (core-operand-imm-value (list-ref bbc-args 4)) 0)
;; fixnum result is tagged after the raw call (shl/or instructions follow).
(check-true
 (ormap (lambda (i)
          (and (eq? (core-instr-op i) 'binop)
               (eq? (list-ref (core-instr-args i) 0) 'shl)))
        (core-fun-instrs bmain)))

(printf "tests/lower/lower: ok\n")
