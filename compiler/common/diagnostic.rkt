#lang racket/base

;; Diagnostics are data.  Passes return them; only the driver/CLI boundary
;; turns a batch into an exception or printed output (see error.rkt).
;;
;; A diagnostic always records:
;;
;;   kind   : stable error category (reader / macro / parse / check / ...)
;;   who    : concrete error source (pass, checker, emit stage, ...)
;;   msg    : human-readable detail
;;   srcloc : #f | (srcloc source start end)   -- compiler source position
;;   form   : datum (never a syntax object: diagnostics stay printable)
;;
;; Output has two detail levels:
;;
;;   default : <source>:<start>-<end>: error[<kind>]: <msg>
;;             (error type + user source location)
;;   debug   : default line + compiler diagnostic origin (`who` and `form`)
;;             (extra compiler-side provenance for debugging)
;;
;; The default level is for normal users and always shows the error type and
;; the source location in user code.  The enhanced debug level additionally
;; shows where inside the compiler pipeline the diagnostic was raised and the
;; offending compiler datum.

(provide (struct-out diagnostic)
         make-diagnostic
         diagnostic->datum
         diagnostic->full-datum
         infer-error-kind
         current-diagnostic-detail
         diagnostic->string
         diagnostics->string
         src->srcloc)

(require racket/string
         "syntax.rkt")

(struct diagnostic (kind who msg srcloc form) #:transparent)
;; srcloc : #f | srcloc
;; form   : datum (never a syntax object: diagnostics stay printable)

;; Diagnostic output detail:
;;   'default -> error type + user source location
;;   'debug   -> default + compiler pipeline origin and offending datum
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
    [(rt-declare) 'declare]
    [(rt-parse) 'parse]
    [(rt-check) 'typecheck]
    [(rt-literal) 'literal]
    [(rt-storage) 'storage]
    [(rt-lower) 'lower]
    [(rt-require module modules module-graph module-expand
      topological-order require provide replace protocol)
     'module]
    [(core-verify verify-core) 'verify]
    [(asm-verify) 'asm]
    [(liveness) 'liveness]
    [(allocate spill-plan) 'alloc]
    [(core emit frame image relax cfg backend pipeline flow) 'backend]
    [(driver cli) 'driver]
    [(expand head syntax syntax-rules syntax-case quasiquote
      phase phase-eval phase-expand phase-prims
      macro-binding macro-interface host-module
      define-syntax with-syntax local-expand module-expand
      define let let* cond when unless and or case begin begin0 not
      lambda if set! quote quote-syntax #%app #%top
      #%define-values #%define-syntaxes #%letrec-values)
     'macro]
    [else 'internal]))

(define (make-diagnostic who msg form
                        #:srcloc [loc #f]
                        #:kind [kind #f])
  (diagnostic (or kind (infer-error-kind who))
              who msg
              loc
              form))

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
        (diagnostic-form d)))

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
      (format "~a\n  compiler-source: ~a\n  compiler-form: ~s"
              base
              (diagnostic-who d)
              (diagnostic-form d))
      base))

(define (diagnostics->string ds [detail (current-diagnostic-detail)])
  (define detail* (normalize-detail detail))
  (string-join (map (lambda (d) (diagnostic->string d detail*)) ds) "\n"))
