#lang racket/base

;; Structured diagnostics.
;;
;; A diagnostic is a struct: kind, who, message, user srcloc, form, and
;; compiler-site.  Printable datum/string views are explicit functions.

(provide (struct-out diagnostic)
         make-diagnostic
         make-diagnostic*
         diagnostic->datum
         diagnostic->full-datum
         current-diagnostic-detail
         diagnostic->string
         diagnostics->string
         srcloc->datum)

(require (for-syntax racket/base racket/path)
         racket/list
         racket/string
         "printable.rkt"
         "scope-set.rkt"
         "syntax.rkt"
         "compiler-site.rkt")

(struct diagnostic (kind who msg srcloc form site)
  #:property prop:printable
  (lambda (self)
    (list 'diagnostic
          (diagnostic-kind self)
          (diagnostic-who self)
          (diagnostic-msg self)
          (diagnostic-srcloc self)
          (diagnostic-form self)
          (diagnostic-site self))))

(define current-diagnostic-detail (make-parameter 'default))

(define (normalize-detail detail)
  (case detail
    [(default short) 'default]
    [(debug enhanced compiler full verbose) 'debug]
    [else detail]))

(define (srcloc->datum loc)
  (cond
    [(srcloc? loc)
     (list 'srcloc
           (srcloc-source loc)
           (srcloc-start loc)
           (srcloc-end loc))]
    [(origin? loc)
     (list 'origin
           (origin-phase loc)
           (origin-tag loc)
           (srcloc->datum (origin-loc loc)))]
    [else #f]))

(define (make-diagnostic* kind who msg srcloc form site)
  (unless (symbol? kind)
    (raise-argument-error 'make-diagnostic* "symbol? kind" kind))
  (diagnostic kind who msg srcloc form site))

(define-syntax (make-diagnostic stx)
  (define (site-expr s)
    (define src (syntax-source s))
    (define src-datum (if (path? src) (path->string src) src))
    #`(make-compiler-site
       '#,src-datum
       #,(syntax-line s)
       #,(syntax-column s)
       #,(syntax-position s)
       #,(syntax-span s)))
  (syntax-case stx ()
    [(_ kind who msg)
     #`(make-diagnostic* kind who msg #f #f #,(site-expr stx))]
    [(_ kind who msg #:srcloc loc)
     #`(make-diagnostic* kind who msg loc #f #,(site-expr stx))]
    [(_ kind who msg #:form form)
     #`(make-diagnostic* kind who msg #f form #,(site-expr stx))]
    [(_ kind who msg #:srcloc loc #:form form)
     #`(make-diagnostic* kind who msg loc form #,(site-expr stx))]
    [(_ kind who msg #:form form #:srcloc loc)
     #`(make-diagnostic* kind who msg loc form #,(site-expr stx))]
    [_ (raise-syntax-error
        'make-diagnostic
        "expected (make-diagnostic kind who msg [#:srcloc loc] [#:form form])"
        stx)]))

(define (diagnostic->datum d)
  (list 'diagnostic
        (diagnostic-kind d)
        (diagnostic-who d)
        (diagnostic-msg d)
        (srcloc->datum (diagnostic-srcloc d))
        (printable->datum (diagnostic-form d))))

(define (diagnostic->full-datum d)
  (append (diagnostic->datum d)
          (list (and (diagnostic-site d)
                     (printable->datum (diagnostic-site d))))))

(define (diagnostic->string d [detail (current-diagnostic-detail)])
  (define detail* (normalize-detail detail))
  (define loc (diagnostic-srcloc d))
  (define base
    (cond
      [(srcloc? loc)
       (format "~a:~a-~a: error[~a:~a]: ~a"
               (or (srcloc-source loc) '?)
               (srcloc-start loc)
               (srcloc-end loc)
               (diagnostic-kind d)
               (or (diagnostic-who d) 'unknown)
               (diagnostic-msg d))]
      [(origin? loc)
       (define inherited (origin-loc loc))
       (define tag (format "~a/~a" (origin-phase loc) (origin-tag loc)))
       (if inherited
           (format "~a:~a-~a: error[~a:~a; origin ~a]: ~a"
                   (or (srcloc-source inherited) '?)
                   (srcloc-start inherited)
                   (srcloc-end inherited)
                   (diagnostic-kind d)
                   (or (diagnostic-who d) 'unknown)
                   tag
                   (diagnostic-msg d))
           (format "error[~a:~a; origin ~a]: ~a"
                   (diagnostic-kind d)
                   (or (diagnostic-who d) 'unknown)
                   tag
                   (diagnostic-msg d)))]
      [else
       (format "error[~a:~a]: ~a [source location: none]"
               (diagnostic-kind d)
               (or (diagnostic-who d) 'unknown)
               (diagnostic-msg d))]))
  (if (eq? detail* 'debug)
      (format "~a\n  compiler-location: ~a\n  compiler-source: ~a\n  compiler-form: ~s"
              base
              (if (diagnostic-site d)
                  (compiler-site->string (diagnostic-site d))
                  "unavailable")
              (diagnostic-who d)
              (printable->datum (diagnostic-form d)))
      base))

(define (diagnostics->string ds [detail (current-diagnostic-detail)])
  (define detail* (normalize-detail detail))
  (string-join (map (lambda (d) (diagnostic->string d detail*)) ds) "\n"))
