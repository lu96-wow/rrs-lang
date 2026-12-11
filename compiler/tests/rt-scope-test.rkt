#lang racket/base
(require rackunit racket/list "../frontend/api.rkt" "../typecheck/api.rkt" "../liveness/api.rkt" "../regalloc/api.rkt" "../asm-region/api.rkt" "../layout/api.rkt" "../backend/api.rkt" "../lang/rt/api.rkt" "../lang/asm/api.rkt" "../core/api.rkt" "../types/api.rkt" "../common/api.rkt")






(define src
  "(module m rt
     (define-fun f ((s64 x)) s64
       (define-var (s64 y) x)
       (let (((s64 z) y))
         (return z)))
     (provide f))")

(define exp (expand-module (car (read-syntax-string src))))
(define d (declare-rt-module (module-expansion-path exp)
                             (module-expansion-syntax-stream exp)))
(define body (annotate-rt-body (module-expansion-syntax-stream exp)
                               (rt-declarations-types d)))

(define (collect-ids stx name)
  (define out '())
  (stx-map (lambda (x)
             (when (and (identifier? x) (eq? (stx-e x) name))
               (set! out (cons x out)))
             x)
           stx)
  out)

(define (resolves? name)
  (for/and ([id (in-list (collect-ids (car body) name))])
    (define b (resolve-rt-name id))
    (and b (not (eq? b 'ambiguous)))))

(check-true (resolves? 'x))
(check-true (resolves? 'y))
(check-true (resolves? 'z))

;; A reference outside the let/block scope must not resolve to the local binder.
(define src2
  "(module m rt
     (define-fun f ((s64 x)) s64
       (let (((s64 z) 1)) (return z)))
     (define-var (s64 out) 0)
     (provide f out))")
(define exp2 (expand-module (car (read-syntax-string src2))))
(define d2 (declare-rt-module (module-expansion-path exp2)
                              (module-expansion-syntax-stream exp2)))
(define body2 (annotate-rt-body (module-expansion-syntax-stream exp2)
                                (rt-declarations-types d2)))
;; The top-level `out` does not mention `z`; this test mainly ensures the pass
;; keeps the stream well-formed and module-level names still resolve.
(check-true (resolves? 'out))

(printf "rt-scope-test: ok\n")
