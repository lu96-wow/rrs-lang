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

;; for-syntax imports a transformer into phase 1, not runtime
(define prog
  (expand-program-string
   "(module (lib) scheme
      (define-syntax helper (syntax-rules () [(_ x) (syntax x)]))
      (provide helper))
    (module (app) scheme
      (require (for-syntax (lib)))
      (define-syntax use
        (lambda (stx) (helper 42)))
      (use))
    (module (runtime-use) scheme
      (require (for-syntax (lib)))
      (helper 1))"))
(check-equal? (last (module-datum prog '(app))) 42)
(check-equal? (last (module-datum prog '(runtime-use))) '(helper 1))

;; phase value export/import
(define prog2
  (expand-program-string
   "(module (plib) scheme
      (begin-for-syntax (define x 42))
      (provide (for-syntax x)))
    (module (papp) scheme
      (require (for-syntax (plib)))
      (define-syntax use
        (lambda (stx)
          (if (= x 42)
              (syntax (quote ok))
              (raise-syntax-error 'use \"bad phase value\" stx))))
      (use))"))
(check-equal? (last (module-datum prog2 '(papp))) '(quote ok))

;; invalid downward phase request produces a diagnostic
(define err
  (with-handlers ([exn? exn-message])
    (expand-program-string
     "(module (slib) scheme
        (begin-for-syntax (define x 1))
        (provide (for-syntax x)))
      (module (sapp) scheme
        (require (only-in (slib) (macro x)))
        (x))")))
(check-true (regexp-match? #rx"phase mismatch" err))


;; a macro imported for-syntax runs in the syntax phase context
(define prog3
  (expand-program-string
   "(module (plib2) scheme
      (define-syntax phase-check
        (lambda (stx)
          (if (= (syntax-local-phase-level) 1)
              (syntax (syntax 77))
              (raise-syntax-error 'phase-check \"not phase 1\" stx))))
      (provide phase-check))
    (module (papp2) scheme
      (require (for-syntax (plib2)))
      (define-syntax use (lambda (stx) (phase-check)))
      (use))"))
(check-equal? (last (module-datum prog3 '(papp2))) 77)

(printf "tests/macro/phase-import: ok\n")
