#lang racket/base

;; Backend extension-point smoke test: profile validation, summary, and a
;; profile-local op with its own verify/emit hooks.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../compiler/backend/api.rkt"
         "../../compiler/flow/api.rkt")

(define b64 '(bnum 64 #t))

(check-equal? (validate-backend-profile rt-profile) '())
(define summary (profile-summary rt-profile))
(check-equal? (cadr (assq 'name (cdr summary))) 'rt)
(check-equal? (cadr (assq 'frame-header (cdr summary))) 24)
(check-equal? (cadr (assq 'barriers (cdr summary)))
              '((call call) (call-ptr call) (tailcall tailcall) (tailcall-ptr tailcall)))
(check-equal? (cadr (assq 'points (cdr summary)))
              '((call (return-point last-arg))
                (call-ptr (return-point last-arg))))

;; A profile can add a world-local op without touching the engine.
(define marker-op
  (make-op-spec 'test-marker
                #:schema '((0 imm))
                #:arity 1
                #:barrier #f
                #:verify (lambda (profile instr) '())
                #:emit (lambda (ctx instr state)
                         (values (list (asm-insn 'addi 'x0 'x0 0)) state))))

(define test-profile
  (backend-profile 'rt-test
                   1
                   rt-roles
                   (append rt-ops (list marker-op))
                   rt-abi
                   rt-pipeline
                   rt-metadata
                   rt-artifact))
(check-equal? (validate-backend-profile test-profile) '())

(define fn
  (make-core-fun 'main 'main '() b64
                 '() '() 'entry
                 (list (make-core-block
                        'entry
                        (list (core-instr 'test-marker #f (core-i 0)))
                        (core-instr 'ret #f (core-i 0))
                        #f))
                 #f))
(define module (make-core-module 'm '() (list fn)))
(check-equal? (verify-core/profile test-profile module) '())
(define-values (result diags)
  (run-backend-module-flow/profile test-profile module))
(check-equal? diags '())
(define final (flow-result-ref result 'final-module))
(define fm (flow-result-ref result 'frame-map))
(define asm (emit-module/profile test-profile final fm))
(define expected (asm-insn 'addi 'x0 'x0 0))
(check-true (and (member expected (asm-items asm)) #t))

(printf "tests/core/profile: ok\n")
