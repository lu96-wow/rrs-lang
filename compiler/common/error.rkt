#lang racket/base

;; Compiler exception boundary and diagnostic conversion.

(provide diagnostic-exn
         diagnostic-exn?
         diagnostic-exn-diagnostics
         syntax-exn
         syntax-exn?
         syntax-exn-who
         syntax-exn-msg
         syntax-exn-srcloc
         syntax-exn-form
         raise-syntax-error
         make-syntax-error
         raise-diagnostic!
         raise-diagnostics!
         exn->diagnostics
         with-diagnostic-boundary)

(require (for-syntax racket/base racket/path)
         racket/list
         "diagnostic.rkt"
         "compiler-site.rkt"
         "syntax.rkt")

(struct diagnostic-exn exn:fail (diagnostics)
  #:transparent)

(struct syntax-exn diagnostic-exn (who msg srcloc form)
  #:transparent)

(define (make-syntax-error who msg form loc site)
  (define srcloc* (or loc (and (stx? form) (stx-srcloc form))))
  (define d (make-diagnostic* 'macro who msg srcloc* form site))
  (syntax-exn (format "~a: ~a" who msg)
              (current-continuation-marks)
              (list d)
              who msg srcloc* form))

(define (raise-syntax-error* who msg form loc site)
  (raise (make-syntax-error who msg form loc site)))

(define-syntax (raise-syntax-error stx)
  (syntax-case stx ()
    [(_ who msg form)
     #`(raise-syntax-error*
         who msg form #f
         (make-compiler-site
          #,(if (path? (syntax-source stx))
                (path->string (syntax-source stx))
                (syntax-source stx))
          #,(syntax-line stx)
          #,(syntax-column stx)
          #,(syntax-position stx)
          #,(syntax-span stx)))]
    [(_ who msg form loc)
     #`(raise-syntax-error*
         who msg form loc
         (make-compiler-site
          #,(if (path? (syntax-source stx))
                (path->string (syntax-source stx))
                (syntax-source stx))
          #,(syntax-line stx)
          #,(syntax-column stx)
          #,(syntax-position stx)
          #,(syntax-span stx)))]
    [_ (raise-syntax-error
         'raise-syntax-error
         "expected (raise-syntax-error who msg form [loc])"
         stx)]))

(define (raise-diagnostic! d [detail (current-diagnostic-detail)])
  (raise-diagnostics! (list d) detail))

(define (raise-diagnostics! ds [detail (current-diagnostic-detail)])
  (when (pair? ds)
    (define message (diagnostics->string ds detail))
    (define head (car ds))
    (define forms (map diagnostic-form ds))
    (define form (if (null? (cdr forms)) (car forms) forms))
    (raise (syntax-exn message
                       (current-continuation-marks)
                       ds
                       (diagnostic-who head)
                       message
                       (diagnostic-srcloc head)
                       form))))

(define (exn->diagnostics e)
  (cond
    [(diagnostic-exn? e) (diagnostic-exn-diagnostics e)]
    [(exn:fail? e)
     (list (make-diagnostic* 'internal 'internal (exn-message e) #f #f #f))]
    [else
     (define msg (if (exn? e) (exn-message e) (format "~a" e)))
     (list (make-diagnostic* 'internal 'internal msg #f #f #f))]))

(define (with-diagnostic-boundary thunk)
  (with-handlers ([diagnostic-exn? (lambda (e) (raise e))]
                  [exn:fail?
                   (lambda (e)
                     (define ds (exn->diagnostics e))
                     (raise (syntax-exn (diagnostics->string ds)
                                        (current-continuation-marks)
                                        ds
                                        'internal
                                        (diagnostics->string ds)
                                        #f
                                        #f)))])
    (thunk)))
