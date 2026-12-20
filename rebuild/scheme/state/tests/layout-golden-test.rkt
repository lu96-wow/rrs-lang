#lang racket/base

;; State layout golden test: compiler layout constants must match the runtime
;; `state-abi.rt` zero-arg syntax macros, and the rt compiler must expand the
;; runtime macros as compile-time constants.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/list
         racket/string
         racket/runtime-path
         "../compiler/layout.rkt"
         "../../../rt/compiler/core/api.rkt"
         "../../../rt/compiler/driver/driver.rkt")

(define-runtime-path here ".")
(define abi-file (build-path here 'up "runtime" "state-abi.rt"))
(define abi-text (file->string abi-file))

(define macro-pattern
  #px"\\(define-syntax\\s+([^\\s]+)\\s+\\(syntax-rules \\(\\) \\[\\(_\\) ([0-9]+)\\]\\)\\)")
(define runtime-macros
  (for/list ([m (in-list (regexp-match* macro-pattern abi-text #:match-select values))])
    (cons (string->symbol (cadr m)) (string->number (caddr m)))))

(check-equal? (length runtime-macros) 106)
(check-equal? (length state-abi-constants) 106)

;; Every runtime macro has a compiler layout constant with the same value.
(define compiler-table
  (for/hash ([p (in-list state-abi-constants)]) (values (car p) (cdr p))))
(for ([p (in-list runtime-macros)])
  (define name (car p))
  (check-true (hash-has-key? compiler-table name)
              (format "compiler layout missing runtime constant ~a" name))
  (check-equal? (hash-ref compiler-table name) (cdr p)
                (format "layout/runtime mismatch for ~a" name)))

;; Every compiler state-abi constant is mirrored at runtime.
(define runtime-names (map car runtime-macros))
(for ([name (in-list (map car state-abi-constants))])
  (check-true (and (memq name runtime-names) #t)
              (format "runtime state-abi missing constant ~a" name)))

;; Frozen layout spot checks.
(check-equal? boundary-state-size 64)
(check-equal? (boundary-state-offset 'bs-live-map) 0)
(check-equal? (boundary-state-offset 'bs-ctx) 8)
(check-equal? world-context-size 192)
(check-equal? (world-context-offset 'wc-scheme-runtime-state) 160)
(check-equal? (world-context-offset 'wc-scheme-stack-size) 184)
(check-equal? init-desc-size 176)
(check-equal? (init-desc-offset 'idesc-scheme-snapshot-arena-end) 168)
(check-equal? runtime-state-size 64)
(check-equal? (runtime-state-offset 'state-snapshot-free-list) 56)
(check-equal? continuation-size 96)
(check-equal? prompt-size 80)
(check-equal? winder-size 40)
(check-equal? mark-size 32)

;; The rt frontend/compiler expands the runtime zero-arg macros into constants.
(define demo-source
  (string-append
   "(module state-abi-check rt\n"
   "  (require scheme.state.abi)\n"
   "  (define (main) s64\n"
   "    (return (+ (bs-size) (wc-size) (idesc-size) (state-size))))\n"
   "  (provide main))\n"
   abi-text))
(define compiled (compile-rt-source demo-source 'state-abi-check.rt))
(check-true (compilation? compiled))
(define main-fun
  (findf (lambda (f) (equal? (core-fun-label f) '(state-abi-check main)))
         (core-module-funs (compilation-core-module compiled))))
(check-not-false main-fun)
(define ret-term (core-block-term (car (core-fun-blocks main-fun))))
(check-equal? (core-instr-op ret-term) 'ret)
(define ret-arg (car (core-instr-args ret-term)))
(check-true (core-operand-imm? ret-arg))
(check-equal? (core-operand-imm-value ret-arg)
              (+ boundary-state-size world-context-size
                 init-desc-size runtime-state-size))

(printf "tests/state/layout-golden: ok\n")
