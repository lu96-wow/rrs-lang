#lang racket/base

;; Diagnostics are data. Translators return/store them; only the driver/CLI
;; boundary converts them into exceptions or user text.

(provide (struct-out diagnostic)
         make-diagnostic diagnostic?
         diagnostic-error? diagnostic-warning? diagnostic-note?
         diagnostic->datum diagnostic->text diagnostics->text
         with-boundary-diagnostics)

(require racket/string
         "srcloc.rkt"
         "id.rkt")

(struct diagnostic
  (diag-id kind severity owner srcloc origin code message data compiler-site)
  #:transparent)

(define (make-diagnostic kind
                         severity
                         owner
                         srcloc
                         origin
                         code
                         message
                         [data '()]
                         [compiler-site #f]
                         #:id [id #f])
  (diagnostic id kind severity owner srcloc origin code message
              data compiler-site))

(define (diagnostic-error? d) (and (diagnostic? d) (eq? (diagnostic-severity d) 'error)))
(define (diagnostic-warning? d) (and (diagnostic? d) (eq? (diagnostic-severity d) 'warning)))
(define (diagnostic-note? d) (and (diagnostic? d) (eq? (diagnostic-severity d) 'note)))

(define (diagnostic->datum d)
  (list 'diagnostic
        (list 'id (diagnostic-diag-id d))
        (list 'kind (diagnostic-kind d))
        (list 'severity (diagnostic-severity d))
        (list 'owner (diagnostic-owner d))
        (list 'srcloc (srcloc->datum (diagnostic-srcloc d)))
        (list 'origin (diagnostic-origin d))
        (list 'code (diagnostic-code d))
        (list 'message (diagnostic-message d))
        (list 'data (diagnostic-data d))
        (list 'compiler-site (diagnostic-compiler-site d))))

(define (diagnostic->text d [debug? #f])
  (define loc (diagnostic-srcloc d))
  (define base
    (format "~a: ~a[~a]: ~a"
            (if loc (srcloc->string loc) "<unknown>")
            (symbol->string (diagnostic-severity d))
            (diagnostic-kind d)
            (diagnostic-message d)))
  (if (and debug? (diagnostic-compiler-site d))
      (format "~a\n  compiler-site: ~s\n  owner: ~s\n  origin: ~s"
              base
              (diagnostic-compiler-site d)
              (diagnostic-owner d)
              (diagnostic-origin d))
      base))

(define (diagnostics->text ds [debug? #f])
  (string-join (map (lambda (d) (diagnostic->text d debug?)) ds) "\n"))

(define (with-boundary-diagnostics thunk)
  (define-values (value diags) (thunk))
  (values value diags))
