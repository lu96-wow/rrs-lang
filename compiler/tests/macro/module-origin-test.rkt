#lang racket/base

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../common/api.rkt"
         "../../frontend/reader.rkt"
         "../../macro/api.rkt")

(define (expand-program-string src)
  (define forms (read-program-string src #:default-paths '()))
  (expand-program forms))

(define (module-datum prog path)
  (map stx->datum
       (vector->list
        (macro-module-syntax (macro-program-module prog path)))))

;; macro-generated nested require propagates origin to the edge
(define prog
  (expand-program-string
   "(module (lib) scheme (define (g) 1) (provide g))
    (module (app) scheme
      (define-syntax req (syntax-rules () [(_) (begin (require (lib)))]))
      (req)
      (define (f) (g)))"))
(define graph (macro-program-module-graph prog))
(define edges
  (for/list ([e (in-list (module-graph-require-edges/from graph '(app)))]
             #:when (module-path=? (require-edge-to e) '(lib)))
    e))
(define edge (car edges))
(check-equal? (require-edge-origin edge) 'macro)
(check-equal? (require-edge-phase edge) 'runtime)

;; macro-generated define-syntax is discovered in env pass
(define prog2
  (expand-program-string
   "(module (gen) scheme
      (define-syntax make-m
        (syntax-rules ()
          [(_ name) (define-syntax name (syntax-rules () [(_ x) (quote x)]))]))
      (make-m answer)
      (answer 42))"))
(check-equal? (last (module-datum prog2 '(gen))) '(quote 42))

;; macro-generated begin-for-syntax definition
(define prog3
  (expand-program-string
   "(module (phasegen) scheme
      (define-syntax def-phase
        (syntax-rules () [(_ name val) (begin-for-syntax (define name val))]))
      (def-phase pv 7)
      (define-syntax use-pv
        (lambda (stx)
          (if (= pv 7)
              (syntax (quote ok))
              (raise-syntax-error 'use-pv \"bad phase value\" stx))))
      (use-pv))"))
(check-equal? (last (module-datum prog3 '(phasegen))) '(quote ok))

;; macro transformer is invoked once (env pass does not re-expand in body pass)
(define prog4
  (expand-program-string
   "(module (once) scheme
      (begin-for-syntax (define hits (box 0)))
      (define-syntax once
        (lambda (stx)
          (if (= (unbox hits) 0)
              (begin (set-box! hits 1) (syntax (quote ok)))
              (raise-syntax-error 'once \"invoked twice\" stx))))
      (once))"))
(check-equal? (last (module-datum prog4 '(once))) '(quote ok))

;; forward macro use still works
(define prog5
  (expand-program-string
   "(module (fwd) scheme
      (define (f) (m 1))
      (define-syntax m (syntax-rules () [(_ x) (quote expanded)])))"))
(check-equal? (last (module-datum prog5 '(fwd))) '(define (f) (quote expanded)))

(printf "tests/macro/module-origin: ok\n")
