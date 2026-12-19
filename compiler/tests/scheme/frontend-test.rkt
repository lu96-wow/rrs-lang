#lang racket/base

;; Scheme reader/macro/declare/parse/lower and live-map metadata tests.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../common/api.rkt"
         "../../macro/api.rkt"
         "../../core/api.rkt"
         "../../flow/api.rkt"
         "../../lang/scheme/api.rkt"
         "../../scheme-driver.rkt")

(define (diag-msgs ds) (map diagnostic-msg ds))

(define (expand-scheme src [path 'm] #:scope-world [world (make-scope-world)])
  (define forms (read-program-string src))
  (define p (expand-program forms #:scope-world world))
  (values (program-module p path) world))

(define (analyze-scheme src [path 'm])
  (define-values (mm world) (expand-scheme src path))
  (analyze-scheme-module mm #:scope-world world))

(define rt-boundary-abi
  (let ([c (compile-scheme-source "(module abi scheme (define (main) 0))" 'abi)])
    (scheme-compilation-rt-abi c)))

(define (finish-core core)
  (check-equal? (verify-core core) '())
  (define-values (result diags)
    (run-backend-module-flow core #:boundary-abi rt-boundary-abi))
  (check-equal? diags '())
  (define final (flow-result-ref result 'final-module))
  (define fm (flow-result-ref result 'frame-map))
  (define asm (flow-result-ref result 'asm))
  (values final fm asm))

(define (find-fun m label)
  (findf (lambda (f) (equal? label (core-fun-label f))) (core-module-funs m)))

;; ---------------------------------------------------------------------------
;; reader + default syntax macros

(define reader-src
  "(module m scheme
     (define (f x)
       (let ((a x) (b 1))
         (cond
           ((< a b) 0)
           (else (and #t (or #f a))))))
     (define quoted '(1 . 2))
     (define (main) (f 41)))")

(define-values (mm-r _w-r) (expand-scheme reader-src))
(define raw-user-forms (map stx->datum (macro-module-syntax mm-r)))
(define (datum-contains? x target)
  (cond
    [(equal? x target) #t]
    [(pair? x) (or (datum-contains? (car x) target)
                   (datum-contains? (cdr x) target))]
    [else #f]))
(check-true (datum-contains? raw-user-forms '(quote (1 . 2))))
(check-true (ormap (lambda (f)
                     (and (pair? f) (eq? (car f) '#%define-values)))
                   raw-user-forms))

(define split-fun
  (let ([n 0])
    (lambda () (begin0 n (set! n (add1 n))))))

;; ---------------------------------------------------------------------------
;; frontend pipeline

(define src1
  "(module m scheme
     (define g 7)
     (define (add x y) (+ x y))
     (define (main)
       (let ((a (add 40 2)))
         (if (= a 42) a g))))")

(define-values (a1 d1) (analyze-scheme src1))
(check-equal? (diag-msgs d1) '())
(define decls1 (s-analysis-declarations a1))
(check-equal? (map scheme-fun-decl-name (scheme-declarations-funs decls1))
              '(add main))
(check-equal? (map scheme-global-decl-name (scheme-declarations-globals decls1))
              '(g))
(check-equal? (s-entry-label (s-analysis-entry a1)) '(m main))

(define core1 (s-analysis-core a1))
(check-equal? (verify-core core1) '())
(check-true (core-fun-scheme? (find-fun core1 '(m main))))
(check-equal? (core-scheme-meta-n-param
               (core-fun-scheme-meta (find-fun core1 '(m add))))
              2)
(for ([sl (in-list (core-fun-slots (find-fun core1 '(m main))))])
  (check-not-false (memq (core-slot-kind sl) '(raw value ptr))))
(check-true (ormap (lambda (i) (eq? (core-instr-op i) 'safepoint))
                   (core-fun-instrs (find-fun core1 '(m main)))))

(define-values (final1 fm1 asm1) (finish-core core1))
(define main-layout (frame-map-layout fm1 '(m main)))
(check-true (frame-layout-scheme? main-layout))
(check-equal? (frame-layout-header main-layout) 16)
(check-equal? (frame-layout-size main-layout) 128)
(check-equal? (map caddr (frame-layout-slots main-layout))
              '(value value value value value raw value))
(check-equal? (map caddr (frame-layout-params main-layout)) '())
;; main has a call safepoint/return plus the comparison boundary return point.
(define main-live (frame-map-live-maps fm1 '(m main)))
(check-equal? (map car main-live) '((sp 0) (ret 0) (ret 1)))

;; safepoint is a liveness barrier and its live-map selects frame slots.
(define add-fun (find-fun core1 '(m add)))
(define back (run-backend add-fun))
(define live (cadr (assq 'live (cdr back))))
(check-true (ormap (lambda (s) (and (eq? (cadr s) 'safepoint) #t))
                   (live-info-barrier-sites
                    (let ([mf (find-fun core1 '(m main))])
                      (define r2 (run-backend mf))
                      (cadr (assq 'live (cdr r2)))))))

;; emit scheme call sequence uses the 2-word frame header and return sequence.
(define asm-items1 (asm-items asm1))
(check-not-false (member (asm-insn 'sd 'x31 'x30 8) asm-items1))
(check-not-false (member (asm-insn 'ld 'x31 'x27 8) asm-items1))

;; module data contains frame-layout/code-desc/live-map/code-map metadata.
(define data1 (emit-module-data final1 fm1))
(define (has-data-label? name)
  (for/or ([it (in-list data1)])
    (and (asm-label? it)
         (equal? (asm-label-name it) name))))
(check-true (has-data-label? '(m main frame-layout)))
(check-true (has-data-label? '(m main code-desc)))
(check-true (has-data-label? '(m main live-map sp 0)))
(check-true (has-data-label? 'scheme-code-map))
(check-true (has-data-label? 'scheme-global-roots))

;; ---------------------------------------------------------------------------
;; precise live-map: dead value slot and live raw slot are excluded

(define (v i) (core-v i))
(define (s i) (core-s i))
(define (im n) (core-i n))
(define (ins op src . args) (apply core-instr op src args))
(define b64 '(bnum 64 #t))

(define dead-slot-fun
  (make-core-fun
   '(m dead) 'dead '() 'val
   (list (make-core-vreg 0 'val 'value "r0" #f)
         (make-core-vreg 1 b64 'raw "r1" #f))
   (list (make-core-slot 0 'val 'value "live")
         (make-core-slot 1 'val 'value "dead")
         (make-core-slot 2 b64 'raw "raw-live"))
   'entry
   (list
    (make-core-block
     'entry
     (list (ins 'store #f 'val (s 0) (im 0) (im 1))
           (ins 'store #f 'val (s 1) (im 0) (im 2))
           (ins 'store #f b64 (s 2) (im 0) (im 3))
           (ins 'safepoint #f 'sp0)
           (ins 'load #f 'val (v 0) (s 0) (im 0))
           (ins 'load #f b64 (v 1) (s 2) (im 0)))
     (ins 'ret #f (v 0))
     #f))
   #f
   (make-core-scheme-meta 0)))

(check-equal? (verify-core (make-core-module 'm '() (list dead-slot-fun))) '())
(define r-dead (run-module-backend (make-core-module 'm '() (list dead-slot-fun))))
(check-equal? (cadr (assq 'diagnostics (cdr r-dead))) '())
(define fm-dead (cadr (assq 'frame-map (cdr r-dead))))
(define dead-live (frame-map-live-maps fm-dead '(m dead)))
(check-equal? (map car dead-live) '(sp0))
(define lm (cadr (car dead-live)))
(check-equal? (tagged-field lm 'live-slots) '(0))
(check-equal? (tagged-field lm 'live-mask) (ids->bits 3 '(0)))
(check-equal? (tagged-field lm 'frame-size) 40)
(check-equal? (tagged-field lm 'kind) 'safepoint)

;; ---------------------------------------------------------------------------
;; diagnostics

(define-values (a-bad d-bad)
  (analyze-scheme
   "(module m scheme (define (main) (let ((x 1) (y unknown)) x)))"))
(check-false a-bad)
(check-true (ormap (lambda (s) (regexp-match? #rx"unbound variable: unknown" s))
                   (diag-msgs d-bad)))

;; closure conversion: lambda gets its own core fun with hidden env params
(define-values (a-clos d-clos)
  (analyze-scheme
   "(module m scheme
      (define (make-adder n) (lambda (x) (+ x n)))
      (define (main) ((make-adder 40) 2)))"))
(check-equal? (diag-msgs d-clos) '())
(define core-clos (s-analysis-core a-clos))
(check-equal? (verify-core core-clos) '())
(define clos-labels (map core-fun-label (core-module-funs core-clos)))
(check-not-false (member '(m make-adder lambda 0) clos-labels))
(define clos-fun
  (findf (lambda (f) (equal? (core-fun-label f) '(m make-adder lambda 0)))
         (core-module-funs core-clos)))
(check-equal? (core-scheme-meta-n-param (core-fun-scheme-meta clos-fun)) 1)
(check-equal? (core-scheme-meta-n-env (core-fun-scheme-meta clos-fun)) 1)
(check-equal? (length (core-fun-params clos-fun)) 2)
(define-values (_final-clos fm-clos _asm-clos) (finish-core core-clos))
(check-equal? (length (frame-layout-params (frame-map-layout fm-clos '(m make-adder lambda 0))))
              2)

;; case-lambda: one closure with clause core functions and a case-desc table.
(define-values (a-case d-case)
  (analyze-scheme
   "(module m scheme
      (define f (case-lambda
                  [() 0]
                  [(x) x]
                  [(x y) (+ x y)]))
      (define (main) (f 40 2)))"))
(check-equal? (diag-msgs d-case) '())
(define core-case (s-analysis-core a-case))
(check-equal? (verify-core core-case) '())
(check-equal? (map scheme-global-decl-name
                   (scheme-declarations-globals (s-analysis-declarations a-case)))
              '(f))
(define case-clause-funs
  (filter (lambda (f)
            (and (core-fun-scheme? f)
                 (assq 'case-lambda
                       (core-scheme-meta-flags (core-fun-scheme-meta f)))))
          (core-module-funs core-case)))
(check-equal? (length case-clause-funs) 3)
(check-equal?
 (map (lambda (f)
        (core-scheme-meta-n-param (core-fun-scheme-meta f)))
      case-clause-funs)
 '(0 1 2))
(check-equal?
 (map (lambda (f)
        (core-scheme-meta-n-env (core-fun-scheme-meta f)))
      case-clause-funs)
 '(0 0 0))
(define-values (final-case fm-case asm-case) (finish-core core-case))
(define data-case (emit-module-data final-case fm-case))
(define (has-case-label? name)
  (for/or ([it (in-list data-case)])
    (and (asm-label? it)
         (equal? (asm-label-name it) name))))
(check-true (has-case-label? '(m #%module-init lambda 0 case-desc)))
(check-true (has-case-label? 'scheme-empty-case-desc))

;; case-lambda free-key union is shared by every clause function.
(define-values (a-case2 d-case2)
  (analyze-scheme
   "(module m scheme
      (define (make n)
        (case-lambda
          [(x) (+ n x)]
          [(x y) (+ n x y)]))
      (define (main) ((make 40) 2)))"))
(check-equal? (diag-msgs d-case2) '())
(define core-case2 (s-analysis-core a-case2))
(check-equal? (verify-core core-case2) '())
(define case2-clauses
  (filter (lambda (f)
            (and (core-fun-scheme? f)
                 (assq 'case-lambda
                       (core-scheme-meta-flags (core-fun-scheme-meta f)))))
          (core-module-funs core-case2)))
(check-equal? (map (lambda (f)
                     (core-scheme-meta-n-env (core-fun-scheme-meta f)))
                   case2-clauses)
              '(1 1))
(check-equal? (map (lambda (f) (length (core-fun-params f))) case2-clauses)
              '(2 3))

;; case-lambda dotted/bare rest clauses: required+rest frame slots and
;; rest arity metadata in code-desc.
(define-values (a-case-rest d-case-rest)
  (analyze-scheme
   "(module m scheme
      (define f (case-lambda
                  [(x . rest) (cons x rest)]
                  [args (length args)]))
      (define (main) (f 1 2 3)))"))
(check-equal? (diag-msgs d-case-rest) '())
(define core-case-rest (s-analysis-core a-case-rest))
(check-equal? (verify-core core-case-rest) '())
(define case-rest-funs
  (filter (lambda (f)
            (and (core-fun-scheme? f)
                 (assq 'case-lambda
                       (core-scheme-meta-flags (core-fun-scheme-meta f)))))
          (core-module-funs core-case-rest)))
(check-equal? (length case-rest-funs) 2)
(check-equal? (map (lambda (f)
                     (core-scheme-arity-info (core-fun-scheme-meta f)))
                   case-rest-funs)
              '((1 1) (1 0)))
(check-equal? (map (lambda (f) (length (core-fun-params f))) case-rest-funs)
              '(2 1))
(check-equal? (map (lambda (f)
                     (core-scheme-meta-n-param (core-fun-scheme-meta f)))
                   case-rest-funs)
              '(2 1))

;; ordinary variadic lambda / define and apply: closure arity metadata,
;; module variadic define lowered as a global closure, and app-list IR.
(define-values (a-var d-var)
  (analyze-scheme
   "(module m scheme
      (define (sum acc . xs) acc)
      (define (f . args) (length args))
      (define (main)
        (let ((g (lambda (a . rest) (+ a (length rest)))))
          (apply g 1 '(2 3)))))"))
(check-equal? (diag-msgs d-var) '())
(define core-var (s-analysis-core a-var))
(check-equal? (verify-core core-var) '())
(check-equal? (map scheme-global-decl-name
                   (scheme-declarations-globals (s-analysis-declarations a-var)))
              '(sum f))
(define main-var (find-fun core-var '(m main)))
(check-true
 (ormap (lambda (i) (eq? (core-instr-op i) 'tailcall-app-list))
        (core-fun-instrs main-var)))
(define var-closure-funs
  (filter (lambda (f)
            (and (core-fun-scheme? f)
                 (assq 'arity
                       (core-scheme-meta-flags (core-fun-scheme-meta f)))))
          (core-module-funs core-var)))
(check-equal? (length var-closure-funs) 3)
(check-equal?
 (map (lambda (f)
        (core-scheme-arity-info (core-fun-scheme-meta f)))
      var-closure-funs)
 '((1 1) (1 1) (1 0)))

;; driver facade: source -> flat image with scheme boot
(define c1 (compile-scheme-source src1 'm))
(check-true (scheme-compilation? c1))
(check-equal? (scheme-compilation-entry c1) '(m main))
(check-true (image? (scheme-compilation-image c1)))
(check-equal? (verify-core (scheme-compilation-core-module c1)) '())

(printf "tests/scheme/frontend: ok\n")
