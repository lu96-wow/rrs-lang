#lang racket/base

;; Scheme <-> rt boundary syntax conformance (L2 manifest semantics).
;;
;; Migrates and rewrites the old boundary QEMU case for the current
;; mixed-reader + explicit `#:rt-manifests` boundary protocol:
;;   - raw/fixnum/boolean/void conversions;
;;   - explicit state-param with leaf/may-gc? flags;
;;   - negative manifest/ABI diagnostics.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/string
         "../../../rt/compiler/common/api.rkt"
         "../../../rt/compiler/common/diagnostic.rkt"
         "../../../rt/compiler/common/error.rkt"
         "../../../rt/compiler/core/api.rkt"
         "../../compiler/api.rkt"
         "../../compiler/driver.rkt"
         "../../../tests/support/qemu.rkt")

(define boundary-source
  "(module rt.boundary rt
     (provide raw-id inc flip noop ctx-id)
     (define (raw-id (b64 x)) b64 (return x))
     (define (inc (b64 x)) b64 (return (+ x 1)))
     (define (flip (b64 x)) b64
       (if (= x 0) (return 1) (return 0)))
     (define (noop (b64 ctx)) void (return))
     (define (ctx-id (b64 x) (b64 ctx)) b64 (return (+ x 1))))
   (module m scheme
     (require rt.boundary)
     (define (main)
       (let ((p (cons 40 2))
             (x (raw-id (cons 40 2)))
             (v (inc 41))
             (b (flip #f))
             (c (ctx-id 41)))
         (begin
           (noop)
           (if (pair? x)
               (if (= (+ (car x) (cdr x)) 42)
                   (if (= v 42)
                       (if b
                           (if (= c 42)
                               (if (= (+ (car p) (cdr p)) 42) 42 0)
                               0)
                           0)
                       0)
                   0)
               0)))))")

(define positive-manifest
  (make-scheme-boundary-manifest
   (list (make-boundary-entry '(rt.boundary raw-id) '(raw) 'raw #f '(leaf))
         (make-boundary-entry '(rt.boundary inc) '(fixnum) 'fixnum #f '(leaf))
         (make-boundary-entry '(rt.boundary flip) '(boolean) 'boolean #f '(leaf))
         (make-boundary-entry '(rt.boundary noop) '() 'void 0 '(may-gc?))
         (make-boundary-entry '(rt.boundary ctx-id) '(fixnum) 'fixnum 1 '(may-gc?)))))

(define c (compile-scheme-source boundary-source 'm
                                 #:rt-manifests
                                 (hash 'rt.boundary positive-manifest)
                                 #:expected (scheme-tag-fixnum 42)))
(check-equal? (scheme-compilation-entry c) '(m main))
(check-equal? (verify-core (scheme-compilation-core-module c)) '())
(define-values (out err)
  (run-qemu-image (scheme-compilation-image c) #:tag "boundary-syntax"))
(check-regexp-match #rx"AOK" out)

(define (failure-text e)
  (string-append
   (exn-message e)
   "\n"
   (string-join
    (for/list ([d (in-list (exn->diagnostics e))])
      (format "~a: ~a" (diagnostic-who d) (diagnostic-msg d)))
    "\n")))

(define (check-negative label rx thunk)
  (define text
    (with-handlers ([exn:fail? failure-text])
      (thunk)
      #f))
  (cond
    [(not text)
     (error 'boundary-syntax "~a: expected compile failure" label)]
    [(regexp-match? rx text) (void)]
    [else
     (error 'boundary-syntax
            "~a: expected diagnostic ~a, got:\n~a" label rx text)]))

;; A scheme require of an rt module with no manifest cannot resolve the
;; boundary call.
(check-negative
 "boundary/missing-manifest"
 #rx"unbound variable: (raw-id|inc|flip|noop|ctx-id)"
 (lambda ()
   (compile-scheme-source boundary-source 'm
                          #:expected (scheme-tag-fixnum 42))))

;; ABI mismatch: `inc` returns raw 8 in rt, so converting it as void is illegal.
(check-negative
 "boundary/ret-mismatch"
 #rx"ret conversion void is incompatible"
 (lambda ()
   (compile-scheme-source
    boundary-source 'm
    #:expected (scheme-tag-fixnum 42)
    #:rt-manifests
    (hash 'rt.boundary
          (make-scheme-boundary-manifest
           (list (make-boundary-entry '(rt.boundary raw-id) '(raw) 'raw #f '(leaf))
                 (make-boundary-entry '(rt.boundary inc) '(fixnum) 'void #f '(leaf))
                 (make-boundary-entry '(rt.boundary flip) '(boolean) 'boolean #f '(leaf))
                 (make-boundary-entry '(rt.boundary noop) '() 'void 0 '(may-gc?))
                 (make-boundary-entry '(rt.boundary ctx-id) '(fixnum) 'fixnum 1 '(may-gc?))))))))

;; state-param index must be inside the rt param list.
(check-negative
 "boundary/state-param-range"
 #rx"state-param index 9 is out of range"
 (lambda ()
   (compile-scheme-source
    boundary-source 'm
    #:expected (scheme-tag-fixnum 42)
    #:rt-manifests
    (hash 'rt.boundary
          (make-scheme-boundary-manifest
           (list (make-boundary-entry '(rt.boundary raw-id) '(raw) 'raw #f '(leaf))
                 (make-boundary-entry '(rt.boundary inc) '(fixnum) 'fixnum #f '(leaf))
                 (make-boundary-entry '(rt.boundary flip) '(boolean) 'boolean #f '(leaf))
                 (make-boundary-entry '(rt.boundary noop) '() 'void 0 '(may-gc?))
                 (make-boundary-entry '(rt.boundary ctx-id) '(fixnum) 'fixnum 9 '(may-gc?))))))))

;; may-gc? requires an explicit state-param.
(check-negative
 "boundary/may-gc-needs-state-param"
 #rx"may-gc\\? entry requires a state-param index"
 (lambda ()
   (compile-scheme-source
    boundary-source 'm
    #:expected (scheme-tag-fixnum 42)
    #:rt-manifests
    (hash 'rt.boundary
          (make-scheme-boundary-manifest
           (list (make-boundary-entry '(rt.boundary raw-id) '(raw) 'raw #f '(leaf))
                 (make-boundary-entry '(rt.boundary inc) '(fixnum) 'fixnum #f '(leaf))
                 (make-boundary-entry '(rt.boundary flip) '(boolean) 'boolean #f '(leaf))
                 (make-boundary-entry '(rt.boundary noop) '() 'void #f '(may-gc?))
                 (make-boundary-entry '(rt.boundary ctx-id) '(fixnum) 'fixnum 1 '(may-gc?))))))))

(printf "tests/scheme/boundary-syntax: ok\n")
