#lang racket/base

;; Complete Scheme surface-syntax frontend/codegen fixed-value test.
;;
;; Covers:
;;   - reader datum normalization (brackets, braces, comments, literals),
;;     shorthand modules, nil/empty distinction, and reader diagnostics;
;;   - default prelude macro expansion to the frozen core forms, including
;;     zero-binding let/let*, let* sequencing, cond/when/unless/and/or/case,
;;     append/list/vector, quasiquote template handling, define-struct/struct,
;;     syntax-rules/syntax-case/with-syntax, and begin-for-syntax phase values;
;;   - declarations, record type codes, generated functions, closure labels,
;;     hidden constant globals, and core IR instruction/boundary-call shapes;
;;   - backend frame-layout/live-map/data-label/asm fixed values;
;;   - malformed syntax diagnostics.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../common/api.rkt"
         "../../common/diagnostic.rkt"
         "../../macro/api.rkt"
         "../../core/api.rkt"
         "../../flow/api.rkt"
         "../../lang/scheme/api.rkt"
         "../../scheme-driver.rkt")

;; ---------------------------------------------------------------------------
;; helpers

(define (diag-msgs ds) (map diagnostic-msg ds))

(define (expand-source src path)
  (define world (make-scope-world))
  (define program
    (expand-program (read-program-string src) #:scope-world world))
  (values (program-module program path) world))

(define (analyze-source src [path 'm] #:scope-world [given-world #f])
  (define world (or given-world (make-scope-world)))
  (define program
    (expand-program (read-program-string src) #:scope-world world))
  (analyze-scheme-module (program-module program path)
                         #:scope-world world))

(define (expand-body src)
  (define-values (mm _w) (expand-source src 'm))
  (for/list ([f (in-list (macro-module-syntax mm))]
             #:when (not (eq? (syntax-head-symbol f) 'require)))
    (stx->datum f)))

(define (main-expanded expr [prelude ""])
  (define forms
    (expand-body
     (format "(module m scheme ~a (define (main) ~a))" prelude expr)))
  (define main-datum (last forms))
  ;; (#%define-values (main) (lambda () expr))
  (caddr (caddr main-datum)))

(define (check-analysis-diag src rx)
  (define-values (a ds) (analyze-source src))
  (check-false a)
  (check-true (ormap (lambda (s) (regexp-match? rx s)) (diag-msgs ds))
              (format "expected diagnostic ~s, got ~s" rx (diag-msgs ds))))

(define (reader-error-message src)
  (with-handlers ([exn:fail? exn-message])
    (read-program-string src)
    #f))

;; ---------------------------------------------------------------------------
;; reader: fixed datums, comments, bracketing, literals, shorthand

(define lex-src
  "(module lex scheme
     ; line comment
     #| outer #| nested |# outer |#
     #;(ignored datum)
     (lists [1 2] {3 . 4} ())
     (quotes 'x `(,y ,@z))
     (chars #\\space #\\newline #\\tab #\\a #\\()
     (bools #t #true #f #false)
     (bytes #u8(0 255) #vu8(1 2))
     (vecs #(1 a) #())
     (syms |a b| ||)
     (str \"a\\n\\t\\r\\a\\b\\v\\f\\0\\\"\\\\\")
     (nums 0 -42 +42 1152921504606846976))")

(check-equal?
 (stx->datum (last (read-program-string lex-src)))
 '(module lex scheme
    (require #%scheme-default-syntax)
    (lists (1 2) (3 . 4) ())
    (quotes 'x `(,y ,@z))
    (chars (#%utf8 space) (#%utf8 newline) (#%utf8 tab) (#%utf8 a)
           (#%utf8 |(|))
    (bools #t #t #f #f)
    (bytes (#%bytes 0 255) (#%bytes 1 2))
    (vecs (#%vector 1 a) (#%vector))
    (syms |a b| ||)
    (str (#%string 97 10 9 13 7 8 11 12 0 34 92))
    (nums 0 -42 42 1152921504606846976)))

;; leading-language shorthand wraps into a module and injects default syntax.
(check-equal?
 (stx->datum (last (read-program-string "scheme (define (main) 42)")))
 '(module (<scheme>) scheme
    (require #%scheme-default-syntax)
    (define (main) 42)))

;; s-expression module paths are preserved.
(check-equal?
 (stx->datum (last (read-program-string
                    "(module (foo bar) scheme (define (main) 42))")))
 '(module (foo bar) scheme
    (require #%scheme-default-syntax)
    (define (main) 42)))

;; empty list and symbol nil are distinct datums.
(check-equal?
 (expand-body
  "(module m scheme
     (define a '())
     (define b 'nil)
     (define c '|nil|)
     (define (main) 0))")
 '((#%define-values (a) (quote ()))
   (#%define-values (b) (quote nil))
   (#%define-values (c) (quote |nil|))
   (#%define-values (main) (lambda () 0))))

;; reader diagnostics
(check-regexp-match #rx"mismatched closing bracket"
                    (reader-error-message
                     "(module m scheme (define x [1 2)))"))
(check-regexp-match #rx"unterminated block comment"
                    (reader-error-message "#| open"))
(check-regexp-match #rx"only exact integer literals"
                    (reader-error-message "(module m scheme (define x 1.5))"))
(check-regexp-match #rx"bytevector element"
                    (reader-error-message "(module m scheme (define x #u8(256)))"))
(check-regexp-match #rx"unterminated list"
                    (reader-error-message "(module m scheme (define x 1)"))

;; ---------------------------------------------------------------------------
;; macro expansion: exact fixed core-form output

(check-equal? (main-expanded "(let () 42)")
              '((lambda () 42)))
(check-equal? (main-expanded "(let ((x 1) (y 2)) (+ x y))")
              '((lambda (x y) (+ x y)) 1 2))
;; regression: zero-binding let* used to fail nested-list matching on `()`.
(check-equal? (main-expanded "(let* () 42)")
              '((lambda () 42)))
(check-equal? (main-expanded "(let* ((x 1)) x)")
              '((lambda (x) ((lambda () x))) 1))
(check-equal? (main-expanded "(let* ((x 1) (y (+ x 1))) (+ x y))")
              '((lambda (x)
                  ((lambda (y) ((lambda () (+ x y)))) (+ x 1)))
                1))
(check-equal?
 (main-expanded "(cond ((= x 0) 10) ((= x 1) 20) (else 30))")
 '(if (= x 0) (begin 10) (if (= x 1) (begin 20) (begin 30))))
(check-equal? (main-expanded "(when t a b)")
              '(if t (begin a b) #f))
(check-equal? (main-expanded "(unless t a b)")
              '(if t #f (begin a b)))
(check-equal? (main-expanded "(and a b c)")
              '(if a (if b c #f) #f))
(check-equal? (main-expanded "(or a b c)")
              '((lambda (t) (if t t ((lambda (t) (if t t c)) b))) a))
(check-equal?
 (main-expanded "(case x ((1 2) a) (else b))")
 '((lambda (case-key)
     (if (member case-key (quote (1 2))) (begin a) (begin b)))
   x))
(check-equal? (main-expanded "(append)")
              '(quote ()))
(check-equal? (main-expanded "(append x y z)")
              '(%append2 x (%append2 y z)))
(check-equal? (main-expanded "(list 1 2)")
              '(cons 1 (cons 2 (quote ()))))
(check-equal? (main-expanded "(vector 1 2)")
              '(list->vector (cons 1 (cons 2 (quote ())))))
(check-equal? (main-expanded "(vector)")
              '(list->vector (quote ())))

;; define-struct and struct macros produce the internal #%define-struct form.
(check-equal?
 (expand-body
  "(module m scheme
     (define-struct p (x y))
     (struct q (a))
     (define (main) 0))")
 '((#%define-struct p (x y))
   (#%define-struct q (a))
   (#%define-values (main) (lambda () 0))))

;; quasiquote stays a quasi-template at the macro boundary, but runtime
;; expressions under depth-1 unquote are macro-expanded.
(check-equal?
 (main-expanded "`(a ,(dbl y))"
                "(define-syntax dbl
                   (syntax-rules () [(_ x) (+ x x)]))")
 '(quasiquote (a (unquote (+ y y)))))

;; begin-for-syntax phase values are consumed by expansion and do not leak.
(check-equal?
 (expand-body
  "(module m scheme
     (begin-for-syntax (define n 40))
     (define-syntax get
       (lambda (stx)
         (syntax-case stx ()
           [(_) (datum->syntax stx n)])))
     (define (main) (get)))")
 '((#%define-values (main) (lambda () 40))))
(check-analysis-diag
 "(module m scheme
    (begin-for-syntax (define n 40))
    (define (main) n))"
 #rx"unbound variable: n")

;; syntax-case/with-syntax/fenders and syntax-rules literals/ellipsis expand
;; deterministically into core forms.
(check-equal?
 (expand-body
  "(module m scheme
     (define-syntax m
       (lambda (stx)
         (syntax-case stx (=>)
           [(_ x => y) (syntax (list x y))]
           [(_ x ...) (with-syntax ((n 9))
                        (syntax (list x ... n)))])))
     (define (a) (m 1 => 2))
     (define (b) (m 1 2 3))
     (define (main) 42))")
 '((#%define-values (a) (lambda () (cons 1 (cons 2 (quote ())))))
   (#%define-values (b)
     (lambda ()
       (cons 1 (cons 2 (cons 3 (cons 9 (quote ())))))))
   (#%define-values (main) (lambda () 42))))

(check-equal?
 (expand-body
  "(module m scheme
     (define-syntax fd
       (lambda (stx)
         (syntax-case stx ()
           [(_ x) (number? (syntax->datum (syntax x))) (syntax (quote number))]
           [(_ x) (syntax (quote other))])))
     (define (main) 0))")
 '((#%define-values (main) (lambda () 0))))

;; replace around a surface `define` expands the leading macro and preserves
;; the replace wrapper for the language core.
(check-equal?
 (expand-body
  "(module m scheme
     (define x 1)
     (replace (define x (+ 40 2)))
     (define (main) x))")
 '((#%define-values (x) 1)
   (replace (#%define-values (x) (+ 40 2)))
   (#%define-values (main) (lambda () x))))

;; ---------------------------------------------------------------------------
;; declarations, types, closure labels, hidden constants, core IR

(define decl-src
  "(module m scheme
     (define-syntax swap
       (syntax-rules () [(_ x y) (list y x)]))
     (begin-for-syntax (define phase-n 40))
     (define g (let () 40))
     (define (helper x) (+ x 2))
     (define (main) (helper g))
     (define-struct point (x y))
     (struct pair2 (a b)))")

(define-values (decl-analysis decl-diags)
  (analyze-source decl-src))
(check-equal? (diag-msgs decl-diags) '())
(define decls (s-analysis-declarations decl-analysis))
(check-equal?
 (map (lambda (f)
        (list (scheme-fun-decl-name f)
              (scheme-fun-decl-label f)
              (scheme-fun-decl-arity f)))
      (scheme-declarations-funs decls))
 '((helper (m helper) 1)
   (main (m main) 0)
   (point (m point) 2)
   (point? (m point?) 1)
   (point-x (m point-x) 1)
   (point-y (m point-y) 1)
   (pair2 (m pair2) 2)
   (pair2? (m pair2?) 1)
   (pair2-a (m pair2-a) 1)
   (pair2-b (m pair2-b) 1)))
(check-equal? (map scheme-global-decl-label (scheme-declarations-globals decls))
              '((m g)))
(check-equal?
 (map (lambda (t)
        (list (scheme-record-decl-name t)
              (scheme-record-decl-type-code t)
              (scheme-record-decl-fields t)))
      (scheme-declarations-types decls))
 '((point 32 (x y)) (pair2 33 (a b))))
(check-equal?
 (map (lambda (e)
        (list (scheme-export-decl-name e)
              (scheme-export-decl-space e)))
      (scheme-declarations-exports decls))
 '((g value)
   (helper value)
   (main value)
   (point type)
   (point value)
   (point? value)
   (point-x value)
   (point-y value)
   (pair2 type)
   (pair2 value)
   (pair2? value)
   (pair2-a value)
   (pair2-b value)))
(check-equal? (s-entry-label (s-analysis-entry decl-analysis)) '(m main))
(check-equal? (verify-core (s-analysis-core decl-analysis)) '())
(check-equal?
 (map core-fun-label (core-module-funs (s-analysis-core decl-analysis)))
 '((m helper) (m main)
   (m point) (m point?) (m point-x) (m point-y)
   (m pair2) (m pair2?) (m pair2-a) (m pair2-b)
   (m #%module-init)))
(check-equal?
 (map scheme-fun-label (scheme-module-funs (s-analysis-module decl-analysis)))
 '((m helper) (m main)
   (m point) (m point?) (m point-x) (m point-y)
   (m pair2) (m pair2?) (m pair2-a) (m pair2-b)))

(define core-src
  "(module m scheme
     (define g 40)
     (define q '(a . b))
     (define (make-counter n)
       (lambda () (begin (set! n (+ n 1)) n)))
     (define (add x y) (+ x y))
     (define (pair-sum a b)
       (let ((p (cons a b))) (+ (car p) (cdr p))))
     (define (main) ((make-counter 40))))")

(define-values (core-analysis core-diags)
  (analyze-source core-src))
(check-equal? (diag-msgs core-diags) '())
(define core (s-analysis-core core-analysis))
(check-equal? (verify-core core) '())
(check-equal?
 (map core-global-label (core-module-globals core))
 '((m %const 0)
   (m g)
   (m q)
   (%scheme-runtime symbol-intern-table)
   (%scheme-control prompt-chain)
   (%scheme-control winders)
   (%scheme-control marks)
   (%scheme-control next-prompt-tag)
   (%scheme-control compose-targets)))
(check-equal?
 (map core-fun-label (core-module-funs core))
 '((m make-counter) (m add) (m pair-sum) (m main)
   (m make-counter lambda 0)
   (m #%module-init)))
(define (find-core-fun m label)
  (findf (lambda (f) (equal? label (core-fun-label f)))
         (core-module-funs m)))
(define counter-fun (find-core-fun core '(m make-counter)))
(define closure-fun (find-core-fun core '(m make-counter lambda 0)))
(check-equal? (core-scheme-meta-n-param
               (core-fun-scheme-meta closure-fun))
              0)
(check-equal? (core-scheme-meta-n-env
               (core-fun-scheme-meta closure-fun))
              1)
(check-equal? (length (core-fun-params closure-fun)) 1)
(check-equal? (length (core-fun-params counter-fun)) 1)
;; make-counter allocates the closure; closure lambda reads/sets its env box.
(check-true
 (ormap (lambda (i) (and (eq? (core-instr-op i) 'safepoint) #t))
        (core-fun-instrs counter-fun)))
;; captured mutable variable is dereferenced/written through its env box.
(check-true
 (let ([ops (map core-instr-op (core-fun-instrs closure-fun))])
   (and (memq 'load ops) (memq 'store ops) #t)))

(define pair-fun (find-core-fun core '(m pair-sum)))
(define pair-boundaries
  (for/list ([i (in-list (core-fun-instrs pair-fun))]
             #:when (eq? (core-instr-op i) 'boundary-call))
    (define args (core-instr-args i))
    (list (core-operand-code-label (cadr args))
          (list-ref args 3))))
(check-not-false
 (member (list '(scheme.objects object-alloc) '(may-gc?))
         pair-boundaries))
(check-not-false
 (member (list '(scheme.objects pair-init) '(leaf))
         pair-boundaries))
(check-not-false
 (member (list '(scheme.objects pair-car) '(leaf))
         pair-boundaries))
(check-not-false
 (member (list '(scheme.objects pair-cdr) '(leaf))
         pair-boundaries))
;; box construction uses a safepoint + alloc + header/field stores.
(define main-fun (find-core-fun core '(m main)))
(check-true
 (ormap (lambda (i) (eq? (core-instr-op i) 'app))
        (core-fun-instrs main-fun)))
;; hidden constant global is initialized by the module init function.
(define init-fun (find-core-fun core '(m #%module-init)))
(check-true
 (ormap (lambda (i)
          (and (eq? (core-instr-op i) 'global-set)
               (equal? (core-operand-global-label (car (core-instr-args i)))
                       '(m %const 0))))
        (core-fun-instrs init-fun)))

;; ---------------------------------------------------------------------------
;; backend codegen: frame layouts, live maps, data labels, asm sequence

(define rt-boundary-abi
  (let ([c (compile-scheme-source "(module abi scheme (define (main) 0))" 'abi)])
    (scheme-compilation-rt-abi c)))

(define-values (flow flow-diags)
  (run-backend-module-flow core #:boundary-abi rt-boundary-abi))
(check-equal? (diag-msgs flow-diags) '())
(define final-module (flow-result-ref flow 'final-module))
(define frame-map (flow-result-ref flow 'frame-map))
(define asm (flow-result-ref flow 'asm))

(define (layout-summary label)
  (define fl (frame-map-layout frame-map label))
  (list (frame-layout-scheme? fl)
        (frame-layout-header fl)
        (frame-layout-size fl)
        (map (lambda (s) (list (car s) (caddr s))) (frame-layout-params fl))
        (map (lambda (s) (list (car s) (caddr s))) (frame-layout-slots fl))
        (map car (frame-map-live-maps frame-map label))))

(check-equal?
 (layout-summary '(m make-counter))
 '(#t 16 88 ((0 value)) ((0 value) (1 raw)) ((sp 0) (sp 1))))
(check-equal?
 (layout-summary '(m add))
 '(#t 16 128 ((0 value) (1 value))
   ((0 value) (1 value) (2 raw) (3 value) (4 value) (5 value) (6 raw))
   ((ret 0) (sp 0) (ret 1) (ret 2) (ret 3))))
(check-equal?
 (layout-summary '(m pair-sum))
 '(#t 16 152 ((0 value) (1 value))
   ((0 value) (1 value) (2 raw) (3 value) (4 value) (5 value) (6 value)
    (7 value) (8 value) (9 raw))
   ((sp 0) (ret 0) (ret 1) (ret 2) (ret 3) (ret 4)
    (sp 1) (ret 5) (ret 6) (ret 7))))
(check-equal?
 (layout-summary '(m main))
 '(#t 16 304 ()
   ((0 value) (1 value) (2 value) (3 raw) (4 value) (5 value)
    (6 value) (7 value) (8 raw) (9 value) (10 value) (11 value)
    (12 value) (13 value) (14 value) (15 value) (16 value) (17 value)
    (18 value) (19 value) (20 raw) (21 raw) (22 raw) (23 raw) (24 raw)
    (25 value) (26 value) (27 value) (28 value))
   ((sp 0) (ret 0) (sp 1) (sp 2) (sp 3) (ret 2) (sp 4) (ret 3)
    (sp 5) (ret 4) (sp 6) (block 2))))
(check-equal?
 (layout-summary '(m make-counter lambda 0))
 '(#t 16 136 ((0 value))
   ((0 value) (1 value) (2 value) (3 raw) (4 value) (5 value) (6 value)
    (7 raw))
   ((ret 0) (sp 0) (ret 1) (ret 2) (ret 3))))

(define data (emit-module-data final-module frame-map))
(define data-labels
  (for/list ([it (in-list data)] #:when (asm-label? it))
    (asm-label-name it)))
(for ([l (in-list '((m pair-sum frame-layout)
                    (m pair-sum code-desc)
                    (m pair-sum live-map sp 0)
                    (m pair-sum live-map ret 0)
                    (m main frame-layout)
                    (m main code-desc)
                    (m make-counter lambda 0 frame-layout)
                    scheme-code-map
                    scheme-global-roots))])
  (check-true (and (member l data-labels) #t)
              (format "missing data label ~s" l)))

(define asm-items-list (asm-items asm))
(check-not-false (member (asm-insn 'sd 'x31 'x30 8) asm-items-list))
(check-not-false (member (asm-insn 'ld 'x31 'x27 8) asm-items-list))

;; ---------------------------------------------------------------------------
;; malformed surface syntax diagnostics

(check-analysis-diag
 "(module m scheme (define (main) (car)))"
 #rx"car expects 1 arguments, got 0")
(check-analysis-diag
 "(module m scheme (define (main) (let ((x 1) (x 2)) x)))"
 #rx"duplicate lambda formal: x")
(check-analysis-diag
 "(module m scheme (define (main) (lambda (x . 1) x)))"
 #rx"lambda formals must be a proper identifier list or rest identifier")
(check-analysis-diag
 "(module m scheme (define (main) (case-lambda [(x . 1) x])))"
 #rx"case-lambda formals must be a proper identifier list or rest identifier")
(check-analysis-diag
 "(module m scheme (define (main) (quote-syntax x)))"
 #rx"quote-syntax is only valid at expansion time")
(check-analysis-diag
 "(module m scheme (define (main) (unquote 1)))"
 #rx"unquote is only valid inside quasiquote")
(check-analysis-diag
 "(module m scheme (define (main) #\\word))"
 #rx"unsupported char literal: word")
(check-analysis-diag
 "(module m scheme (define x 1) (define x 2) (define (main) x))"
 #rx"duplicate module definition: x")
;; entry selection/arity is checked at program analysis, not module analysis.
(define entry-world (make-scope-world))
(define entry-program
  (expand-program
   (read-program-string
    "(module m scheme (define (main x) x))")
   #:scope-world entry-world))
(define-values (entry-analysis entry-diags)
  (analyze-scheme-program entry-program (entry-module 'm)
                          #:scope-world entry-world))
(check-false entry-analysis)
(check-true
 (ormap (lambda (s) (regexp-match? #rx"entry function must take no parameters" s))
        (diag-msgs entry-diags)))
(check-analysis-diag
 "(module m scheme (define (main) (begin)))"
 #rx"empty begin")
(check-analysis-diag
 "(module m scheme (define (main) (set! missing 1)))"
 #rx"set! target is not a mutable variable: missing")

(printf "tests/scheme/syntax-frontend: ok\n")
