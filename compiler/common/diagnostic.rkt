#lang racket/base

;; Diagnostics are data.  Passes return them; only the driver/CLI boundary
;; turns a batch into an exception or prints them (see error.rkt).
;;
;; A diagnostic always records:
;;
;;   kind   : stable error category (reader / macro / parse / check / ...)
;;   who    : concrete error source (pass, checker, emit stage, ...)
;;   msg    : human-readable detail
;;   srcloc : #f | (srcloc source start end)   -- user source location
;;   form   : datum (never a syntax object: diagnostics stay printable)
;;   site   : #f | (site file line column position span)
;;            -- compiler source location where the diagnostic was created
;;
;; Output has two detail levels:
;;
;;   default : <source>:<start>-<end>: error[<kind>]: <msg>
;;             (error type + user source location)
;;   debug   : default line + compiler source location/source/form
;;             (compiler's own source location, for debugging)
;;
;; `make-diagnostic` is a macro so it can capture the compiler source location
;; of its call site at expansion time.  No message text is ever parsed.

(require (for-syntax racket/base "compiler-site.rkt")
         racket/string
         "syntax.rkt"
         "compiler-site.rkt")

(provide (struct-out diagnostic)
         make-diagnostic
         make-diagnostic*
         diagnostic->datum
         diagnostic->full-datum
         infer-error-kind
         current-diagnostic-detail
         diagnostic->string
         diagnostics->string
         src->srcloc
         compiler-site?
         make-compiler-site
         compiler-site-source
         compiler-site-line
         compiler-site-column
         compiler-site-position
         compiler-site-span
         compiler-site->string)

(struct diagnostic (kind who msg srcloc form site) #:transparent)
;; srcloc : #f | (srcloc source start end)  -- user code
;; site   : #f | compiler-site              -- compiler code

;; Diagnostic output detail:
;;   'default -> error type + user source location
;;   'debug   -> default + compiler source location + who/form
(define current-diagnostic-detail (make-parameter 'default))

(define (normalize-detail detail)
  (case detail
    [(default short) 'default]
    [(debug enhanced compiler full verbose) 'debug]
    [else detail]))

;; Map a concrete `who` (pass/source) to a stable broad error kind.
;; Only explicit symbol tables are used: error classification never inspects
;; or parses the text of a message or symbol name.
(define (infer-error-kind who)
  (case who
    [(reader) 'reader]
    [(rt-declare scheme-declare) 'declare]
    [(rt-parse scheme-parse) 'parse]
    [(rt-check rt-optimize) 'typecheck]
    [(rt-literal) 'literal]
    [(rt-storage) 'storage]
    [(rt-lower scheme-lower) 'lower]
    [(rt-require scheme-require scheme-provide
      module modules module-graph module-expand
      topological-order require provide replace protocol)
     'module]
    [(core-verify verify-core) 'verify]
    [(asm-verify) 'asm]
    [(liveness) 'liveness]
    [(allocate spill-plan) 'alloc]
    [(core emit frame image relax cfg backend pipeline flow) 'backend]
    [(driver cli) 'driver]
    [(expand head syntax syntax-rules syntax-case quasiquote
      phase phase-eval phase-expand phase-prims macro-graph
      macro-binding macro-interface host-module
      define-syntax with-syntax local-expand module-expand
      define let let* cond when unless and or case begin begin0 not
      lambda if set! quote quote-syntax #%app #%top
      #%define-values #%define-syntaxes #%letrec-values)
     'macro]
    [else 'internal]))

;; Positional implementation used by macros and by the error boundary.
(define (make-diagnostic* who msg form loc kind site)
  (diagnostic (or kind (infer-error-kind who))
              who msg
              loc
              form
              site))

(define-syntax (make-diagnostic stx)
  (define (site-of s) (syntax->compiler-site s))
  (syntax-case stx ()
    [(_ who msg form)
     #`(make-diagnostic* who msg form #f #f (quote #,(site-of stx)))]
    [(_ who msg form #:srcloc loc)
     #`(make-diagnostic* who msg form loc #f (quote #,(site-of stx)))]
    [(_ who msg form #:kind kind)
     #`(make-diagnostic* who msg form #f kind (quote #,(site-of stx)))]
    [(_ who msg form #:srcloc loc #:kind kind)
     #`(make-diagnostic* who msg form loc kind (quote #,(site-of stx)))]
    [(_ who msg form #:kind kind #:srcloc loc)
     #`(make-diagnostic* who msg form loc kind (quote #,(site-of stx)))]
    [_ (raise-syntax-error 'make-diagnostic
                           "expected (make-diagnostic who msg form [#:srcloc loc] [#:kind kind])"
                           stx)]))

;; Convert rt `(src source start end)` or syntax srcloc to `srcloc`.
(define (src->srcloc src)
  (cond
    [(not src) #f]
    [(srcloc? src) src]
    [(and (pair? src) (eq? (car src) 'src) (= 4 (length src)))
     (srcloc (cadr src) (caddr src) (cadddr src))]
    [(and (stx? src) (stx-srcloc src)) (stx-srcloc src)]
    [else #f]))

(define (diagnostic->datum d)
  ;; Backward-compatible printable view.
  (list 'diagnostic (diagnostic-who d) (diagnostic-msg d) (diagnostic-form d)))

(define (diagnostic->full-datum d)
  (list 'diagnostic
        (diagnostic-kind d)
        (diagnostic-who d)
        (diagnostic-msg d)
        (diagnostic-srcloc d)
        (diagnostic-form d)
        (diagnostic-site d)))

(define (diagnostic->string d [detail (current-diagnostic-detail)])
  (define detail* (normalize-detail detail))
  (define loc (diagnostic-srcloc d))
  (define base
    (if loc
        (format "~a:~a-~a: error[~a]: ~a"
                (or (srcloc-source loc) '?)
                (srcloc-start loc)
                (srcloc-end loc)
                (diagnostic-kind d)
                (diagnostic-msg d))
        (format "error[~a]: ~a [source location: none]"
                (diagnostic-kind d)
                (diagnostic-msg d))))
  (if (eq? detail* 'debug)
      (let ([site (diagnostic-site d)])
        (format "~a\n  compiler-location: ~a\n  compiler-source: ~a\n  compiler-form: ~s"
                base
                (if site (compiler-site->string site) "unavailable")
                (diagnostic-who d)
                (diagnostic-form d)))
      base))

(define (diagnostics->string ds [detail (current-diagnostic-detail)])
  (define detail* (normalize-detail detail))
  (string-join (map (lambda (d) (diagnostic->string d detail*)) ds) "\n"))
