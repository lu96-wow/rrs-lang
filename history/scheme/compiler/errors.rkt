#lang racket/base

(provide scheme-fail
         scheme-fail*
         with-scheme-diagnostics
         make-scheme-diagnostic
         make-scheme-diagnostic*)

(require (for-syntax racket/base "../../rt/compiler/common/compiler-site.rkt")
         "../../rt/compiler/common/api.rkt"
         "../../rt/compiler/common/diagnostic.rkt"
         "../../rt/compiler/common/error.rkt"
         "../../rt/compiler/common/compiler-site.rkt")

(struct scheme-fail-exn diagnostic-exn (diagnostic) #:transparent)

(define (scheme-kind who)
  (cond
    [(regexp-match? #rx"declare" (symbol->string who)) 'declare]
    [(regexp-match? #rx"parse" (symbol->string who)) 'parse]
    [(regexp-match? #rx"lower" (symbol->string who)) 'lower]
    [(regexp-match? #rx"require" (symbol->string who)) 'module]
    [(regexp-match? #rx"provide" (symbol->string who)) 'module]
    [else 'internal]))

(define (make-scheme-diagnostic* who msg form src site)
  (define loc (or (src->srcloc src)
                  (and (stx? form) (stx-srcloc form))))
  (make-diagnostic* who msg
                    (if (stx? form) (stx->datum form) form)
                    loc
                    (scheme-kind who)
                    site))

(define-syntax (make-scheme-diagnostic stx)
  (syntax-case stx ()
    [(_ who msg form src)
     #`(make-scheme-diagnostic* who msg form src
                                (quote #,(syntax->compiler-site stx)))]))

(define (scheme-fail* who msg form src site)
  (define d (make-scheme-diagnostic* who msg form src site))
  (raise (scheme-fail-exn (format "~a: ~a" who msg)
                          (current-continuation-marks)
                          (list d)
                          d)))

(define-syntax (scheme-fail stx)
  (syntax-case stx ()
    [(_ who msg form src)
     #`(scheme-fail* who msg form src
                     (quote #,(syntax->compiler-site stx)))]))

(define (with-scheme-diagnostics thunk)
  (with-handlers ([diagnostic-exn?
                   (lambda (e)
                     (values #f (diagnostic-exn-diagnostics e)))])
    (define-values (out diags) (thunk))
    (values out diags)))
