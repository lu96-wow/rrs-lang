#lang racket/base
(require rackunit racket/list "../frontend/api.rkt" "../typecheck/api.rkt" "../liveness/api.rkt" "../regalloc/api.rkt" "../asm-region/api.rkt" "../layout/api.rkt" "../backend/api.rkt" "../lang/rt/api.rkt" "../lang/asm/api.rkt" "../common/api.rkt" "../types/api.rkt" "../driver/api.rkt" "../core/api.rkt")




;; rt `cond` prelude macro + constant-test elimination.



(define (expanded path src)
  (define pe (expand-rt-program (read-syntax-string src)))
  (map stx->datum
       (module-expansion-syntax-stream
        (hash-ref (program-expansion-expansions pe) path))))

(define (analysis src)
  (analyze-program (expand-rt-program (read-syntax-string src))))

;; cond is a phase-0 rt prelude macro, not a language core form.
(check-equal?
 (expanded 'm "(module m rt
                 (define-fun f ((s64 x)) s64
                   (return (cond [(< x 0) 0] [(= x 0)] [else x])))
                 (provide f))")
 '((define-fun f ((s64 x)) s64
     (return (if (< x 0)
                 0
                 (let (((bool cond-tmp) (= x 0)))
                   (if cond-tmp cond-tmp x)))))))

;; => uses rt's lambda-ptr-call rather than first-class procedure application.
(define arrow-expansion
  (car (expanded 'm "(module m rt
                       (define-fun f ((s64 x)) s64
                         (return (cond [(< x 0) => (lambda-ptr id)] [else x])))
                       (provide f))")))
(check-true (regexp-match? #rx"lambda-ptr-call" (format "~s" arrow-expansion)))

;; else must be the last clause.
(check-exn syntax-exn?
           (lambda ()
             (expand-rt-program
              (read-syntax-string
               "(module m rt
                  (define-fun f ((s64 x)) s64
                    (return (cond [else x] [#t 1])))
                  (provide f))"))))

;; A test-only clause has type bool and can join with an else clause.
(check-true
 (program-analysis?
  (analysis "(module m rt
               (define-fun f ((s64 x)) bool
                 (return (cond [(= x 0)] [else #f])))
               (provide f))")))

;; Clause bodies are blocks, so block-local declarations work.
(check-true
 (program-analysis?
  (analysis "(module m rt
               (define-fun f ((bool c)) s64
                 (return (cond [c (define (s64 y) 1) (+ y 1)] [else 2])))
               (provide f))")))

;; Module definitions shadow the rt prelude macro through the prelude scope.
(check-equal?
 (expanded 'm "(module m rt
                 (define-syntax cond (syntax-rules () ((_ x) 7)))
                 (define-fun f () s64 (return (cond 1)))
                 (provide f))")
 '((define-fun f () s64 (return 7))))

;; Non-bool tests are rejected after expansion.
(check-exn exn:fail?
           (lambda ()
             (analysis "(module m rt
                          (define-fun f ((s64 x)) s64
                            (return (cond [x 1] [else 2])))
                          (provide f))")))

;; Cond branches still join like if.
(check-exn exn:fail?
           (lambda ()
             (analysis "(module m rt
                          (define-fun f ((bool c)) s64
                            (return (cond [c 1] [else false])))
                          (provide f))")))

(define (function-code pa name)
  (define m (hash-ref (program-analysis-checked pa)
                      (car (program-analysis-runtime-order pa))))
  (define bm (lower-module m))
  (findf (lambda (c) (eq? (key-name (bir-code-sym c)) name))
         (bir-module-codes bm)))

(define (branches? c)
  (for/or ([b (in-list (bir-code-blocks c))])
    (define t (bir-block-term b))
    (or (i-brz? t) (i-brnz? t))))

;; Every cond test is a compile-time constant: the selected branch wins and no
;; conditional branch reaches BIR.
(define pa-const
  (analysis "(module m rt
               (struct S ((x s64)))
               (define-fun f ((s64 x)) s64
                 (return (cond [(= (sizeof S) 4) 1]
                               [(= (sizeof S) 8) 2]
                               [else x])))
               (provide f))"))
(check-false (branches? (function-code pa-const 'f)))

;; A runtime test is preserved.
(define pa-run
  (analysis "(module m rt
               (define-fun f ((s64 x)) s64
                 (return (cond [(< x 0) 0] [else x])))
               (provide f))"))
(check-true (branches? (function-code pa-run 'f)))

(printf "rt-cond-test: ok\n")
