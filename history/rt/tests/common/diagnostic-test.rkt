#lang racket/base

;; Unified diagnostics: kind/source/location data, two output levels, and
;; exception-boundary provenance preservation.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/string
         "../../compiler/common/api.rkt"
         "../../compiler/common/diagnostic.rkt"
         "../../compiler/common/error.rkt"
         "../../compiler/driver/driver.rkt")

;; Error kinds are derived from explicit source symbols, not message text.
(check-equal? (infer-error-kind 'rt-parse) 'parse)
(check-equal? (infer-error-kind 'rt-check) 'typecheck)
(check-equal? (infer-error-kind 'rt-declare) 'declare)
(check-equal? (infer-error-kind 'rt-lower) 'lower)
(check-equal? (infer-error-kind 'asm-verify) 'asm)
(check-equal? (infer-error-kind 'core-verify) 'verify)
(check-equal? (infer-error-kind 'allocate) 'alloc)
(check-equal? (infer-error-kind 'emit) 'backend)
(check-equal? (infer-error-kind 'driver) 'driver)
(check-equal? (infer-error-kind 'rt-require) 'module)
(check-equal? (infer-error-kind 'unknown-pass) 'internal)

;; Two rendering levels: default shows error type + user source location;
;; debug additionally shows compiler pipeline origin and offending datum.
(define loc (srcloc 'demo.rt 12 19))
(define d (make-diagnostic 'rt-parse "unbound variable: x" 'x #:srcloc loc))
(check-equal? (diagnostic-kind d) 'parse)
(check-equal? (diagnostic-who d) 'rt-parse)
(check-equal? (diagnostic-srcloc d) loc)
(check-equal? (diagnostic->string d)
              "demo.rt:12-19: error[parse]: unbound variable: x")
(check-true (compiler-site? (diagnostic-site d)))
(check-true (string-contains? (compiler-site-source (diagnostic-site d))
                              "diagnostic-test.rkt"))
(check-true (> (compiler-site-line (diagnostic-site d)) 0))
(check-true (string-contains? (diagnostic->string d) "demo.rt:12-19"))
(check-false (string-contains? (diagnostic->string d) "compiler-source"))
(check-false (string-contains? (diagnostic->string d) "compiler-location"))
(define d-debug (diagnostic->string d 'debug))
(check-true (string-contains? d-debug "demo.rt:12-19: error[parse]:"))
(check-true (string-contains? d-debug "compiler-location: "))
(check-true (string-contains? d-debug "diagnostic-test.rkt:"))
(check-true (string-contains? d-debug "compiler-source: rt-parse"))
(check-true (string-contains? d-debug "compiler-form: x"))

(define no-loc (make-diagnostic 'core-verify "bad shape" 'x))
(check-equal? (diagnostic->string no-loc)
              "error[verify]: bad shape [source location: none]")

(parameterize ([current-diagnostic-detail 'debug])
  (check-equal? (diagnostic->string d)
                (diagnostic->string d 'debug)))

(check-equal? (src->srcloc '(src "a.rt" 3 9)) (srcloc "a.rt" 3 9))
(check-false (src->srcloc #f))

;; A batch is rendered one diagnostic per line and raised as syntax-exn.
(check-equal? (diagnostics->string (list d no-loc))
              "demo.rt:12-19: error[parse]: unbound variable: x\nerror[verify]: bad shape [source location: none]")
(check-equal? (raise-diagnostics! '()) (void))
(define raised
  (with-handlers ([syntax-exn? (lambda (e) e)])
    (raise-diagnostics! (list d))
    #f))
(check-true (syntax-exn? raised))
(check-equal? (exn->diagnostics raised) (list d))

;; Generic host exns do not parse their message; they become internal source.
(define raw (with-handlers ([exn:fail? (lambda (e) e)])
              (error 'some-pass "raw failure")))
(define raw-diag (car (exn->diagnostics raw)))
(check-equal? (diagnostic-kind raw-diag) 'internal)
(check-equal? (diagnostic-who raw-diag) 'internal)
(check-equal? (diagnostic-msg raw-diag) "some-pass: raw failure")

;; The driver boundary preserves reader provenance and source location.
(define reader-exn
  (with-handlers ([exn:fail? (lambda (e) e)])
    (compile-rt-source
     "rt\n(define (main) void '() (return))\n"
     'diag-reader.rt)))
(define reader-diag (car (exn->diagnostics reader-exn)))
(check-equal? (diagnostic-kind reader-diag) 'reader)
(check-equal? (diagnostic-who reader-diag) 'reader)
(check-true (srcloc? (diagnostic-srcloc reader-diag)))
(check-equal? (srcloc-source (diagnostic-srcloc reader-diag)) 'diag-reader.rt)
(check-true
 (string-contains? (diagnostic->string reader-diag) "diag-reader.rt:"))
(define reader-debug (diagnostic->string reader-diag 'debug))
(check-true (string-contains? reader-debug "compiler-source: reader"))
(check-true (string-contains? reader-debug "compiler-location: "))
(check-true (string-contains? reader-debug "rebuild/rt/frontend/reader/"))

;; Parse/check diagnostics retain kind, source, and source position.
(define parse-exn
  (with-handlers ([exn:fail? (lambda (e) e)])
    (compile-rt-source
     "(module m rt\n  (define (main) void\n    (let (((s64 a) b)) (return)))\n  (provide main))\n"
     'diag-parse.rt)))
(define parse-diag (car (exn->diagnostics parse-exn)))
(check-equal? (diagnostic-kind parse-diag) 'parse)
(check-equal? (diagnostic-who parse-diag) 'rt-parse)
(check-true (srcloc? (diagnostic-srcloc parse-diag)))
(define parse-debug (diagnostic->string parse-diag 'debug))
(check-true (string-contains? parse-debug "compiler-location: "))
(check-true (string-contains? parse-debug "rebuild/rt/frontend/parse/"))

(printf "tests/common/diagnostic: ok\n")
