#lang racket/base

;; Scheme backend emit foundation tests: base ops/call/ret/safepoint emission
;; through the profile-driven flow, plus scheme rodata metadata generation.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../../rt/compiler/common/api.rkt"
         "../../../rt/compiler/common/diagnostic.rkt"
         "../../../rt/compiler/macro/api.rkt"
         "../../../rt/compiler/core/api.rkt"
         "../../../rt/compiler/core/link-contract.rkt"
         "../../../rt/compiler/flow/api.rkt"
         "../../compiler/reader.rkt"
         "../../compiler/frontend.rkt"
         "../../compiler/imports.rkt"
         "../../compiler/boundary/manifest.rkt"
         "../../compiler/datum.rkt"
         "../../compiler/backend/profile.rkt"
         "../../state/compiler/gc-abi.rkt")

(define (lower-source label src [mp 'm] #:boundaries [boundaries '()] #:imports [imports '()])
  (define world (make-scope-world))
  (define program
    (expand-program
     (read-program-string src mp #:module-path mp)
     #:scope-world world))
  (define mm (program-module program mp))
  (define-values (analysis diags)
    (analyze-scheme-module mm
                           #:scope-world world
                           #:imports imports
                           #:boundaries boundaries))
  (check-equal? diags '() (format "~a frontend diagnostics" label))
  (define core (s-analysis-core analysis))
  (define-values (result bdiags)
    (run-backend-module-flow/profile scheme-profile core))
  (check-equal? bdiags '() (format "~a backend diagnostics" label))
  (values core result))

(define (check-emitted label src)
  (define-values (core result) (lower-source label src))
  (define final (flow-result-ref result 'final-module))
  (define frame-map (flow-result-ref result 'frame-map))
  (define asm (flow-result-ref result 'asm))
  (check-true (asm? asm))
  (check-true (> (length (asm-items asm)) 0))
  (define meta (emit-module-metadata/profile scheme-profile final frame-map))
  (check-true (pair? meta))
  (define meta-datum meta)
  (check-true
   (for/or ([it (in-list meta-datum)])
     (and (pair? it) (eq? (car it) 'label)
          (equal? (cadr it) 'scheme-code-map))))
  (check-true
   (for/or ([it (in-list meta-datum)])
     (and (pair? it) (eq? (car it) 'label)
          (equal? (cadr it) 'scheme-global-roots))))
  (check-true
   (for/or ([it (in-list meta-datum)])
     (and (pair? it) (eq? (car it) 'label)
          (let ([x (cadr it)])
            (and (list? x)
                 (pair? x)
                 (eq? (last x) 'frame-layout))))))
  (values core asm meta))

(define (check-emitted! label src)
  (call-with-values (lambda () (check-emitted label src))
                    (lambda _ (void))))

;; literal
(check-emitted! 'lit "(module m scheme (define (main) 42) (provide main))")

;; if/branch + jumps
(check-emitted! 'if
  "(module m scheme (define (main x) (if x 1 2)) (provide main))")

;; static call + call return label + safepoint
(define-values (call-core call-asm call-meta)
  (check-emitted 'call
   "(module m scheme
      (define (f x) x)
      (define (main) (begin (f 9) 42))
      (provide main f))"))
(check-equal? (map core-fun-label (core-module-funs call-core))
              '((m f) (m main)))
(define (datum-mentions? x sym)
  (cond
    [(eq? x sym) #t]
    [(pair? x) (or (datum-mentions? (car x) sym)
                   (datum-mentions? (cdr x) sym))]
    [(vector? x)
     (for/or ([y (in-vector x)]) (datum-mentions? y sym))]
    [else #f]))

;; Scheme emits its own local helper labels and never reaches into rt's
;; rt-stack/stack-fault/underflow_entry locals.
(check-true
 (ormap (lambda (it)
          (and (asm-label? it)
               (eq? (asm-label-name it) 'scheme-stack-fault)))
        (asm-items call-asm)))
(check-false (datum-mentions? (asm-items call-asm) 'rt-stack))
(check-false (datum-mentions? (asm-items call-asm) 'stack-fault))
(check-true
 (ormap (lambda (it)
          (and (asm-label? it)
               (datum-mentions? (asm-label-name it) 'ret)))
        (asm-items call-asm)))

;; closure allocation + dynamic app + rest/GC slow path emission
(define-values (clos-core clos-asm clos-meta)
  (check-emitted 'closure
   "(module m scheme
      (define (f x) (lambda (y) y))
      (define (main) ((f 1) 2))
      (provide main f))"))
(check-equal? (map core-fun-label (core-module-funs clos-core))
              '((m f) (m main) (m f lambda 0)))
(check-true
 (ormap (lambda (it)
          (and (asm-label? it)
               (datum-mentions? (asm-label-name it) 'alloc-slow)))
        (asm-items clos-asm)))
(check-true
 (ormap (lambda (it)
          (and (pair? it) (eq? (car it) 'label)
               (datum-mentions? (cadr it) 'app-args)))
        clos-meta))

;; continuation control ops: snapshot-capture/resume-point/resume-continuation
(check-emitted! 'callcc
  "(module m scheme
     (define (main) (call/cc (lambda (k) 1)))
     (provide main))")

;; full control state lowering surface (prompt/abort/wind/marks/escape)
(check-emitted! 'call-ec
  "(module m scheme
     (define (main) (call/ec (lambda (k) 1)))
     (provide main))")
(check-emitted! 'prompt
  "(module m scheme
     (define (main) (call-with-continuation-prompt (lambda () 1)))
     (provide main))")
(check-emitted! 'abort
  "(module m scheme
     (define (main)
       (abort-current-continuation (make-continuation-prompt-tag) 1))
     (provide main))")
(check-emitted! 'dynamic-wind
  "(module m scheme
     (define (main)
       (dynamic-wind (lambda () 1) (lambda () 2) (lambda () 3)))
     (provide main))")
(check-emitted! 'marks
  "(module m scheme
     (define (main) (%with-continuation-mark 1 2 (lambda () 3)))
     (provide main))")
(check-emitted! 'mark-first
  "(module m scheme
     (define (main) (continuation-mark-set-first 1 0))
     (provide main))")

;; L2 boundary-call with explicit external L1 export ABI (state-param = 0)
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
(define babi
  (make-code-abi 48 24
                 (list (make-code-abi-param 0 24 'raw 8 8)
                       (make-code-abi-param 1 32 'raw 8 8))
                 (make-code-ret 'raw 8)))
(define bexport (make-code-export '(rt.demo inc) babi))
(define-values (bresult bbdiags)
  (run-backend-module-flow/profile
   scheme-profile bcore
   #:options (list (cons 'boundary-exports (list bexport)))))
(check-equal? bbdiags '())
(define basm (flow-result-ref bresult 'asm))
(check-true
 (ormap (lambda (it)
          (and (asm-insn? it)
               (eq? (asm-insn-mnemonic it) 'j)
               (let ([ops (asm-insn-operands it)])
                 (and (pair? ops)
                      (asm-sym? (car ops))
                      (equal? (asm-sym-label (car ops)) '(rt.demo inc))))))
        (asm-items basm)))
;; boundary emitter uses the explicit L2 state-param and the scheme-owned
;; recovery cell rather than rt-stack internals.
(check-true
 (ormap (lambda (it)
          (and (asm-insn? it)
               (ormap (lambda (op)
                        (and (asm-sym? op)
                             (equal? (asm-sym-label op)
                                     '(%scheme-runtime boundary-state-ptr))))
                      (asm-insn-operands it))))
        (asm-items basm)))
(check-false (datum-mentions? (asm-items basm) 'rt-stack))
;; GC slow-path ABI is explicit scheme state ABI (state index 0).
(check-equal? gc-boundary-state-param 0)
(check-equal? gc-boundary-frame-size 32)
(check-equal? gc-boundary-param-offset 24)

(printf "tests/backend/emit: ok\n")
