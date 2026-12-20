#lang racket/base

;; L2 scheme boundary manifest tests: shape validation, printable round-trip,
;; and ABI matching against L1 raw code exports.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/string
         "../../compiler/boundary/manifest.rkt"
         "../../../rt/compiler/core/link-contract.rkt"
         "../../../rt/compiler/common/diagnostic.rkt")

(define (param i offset)
  (make-code-abi-param i offset 'raw 8 8))

(define (code-export label params ret)
  (make-code-export
   label
   (make-code-abi 64 24 params ret)))

(define raw-ret (make-code-ret 'raw 8))
(define void-ret (make-code-ret 'void))

(define exports
  (list
   ;; object-alloc(size raw) -> raw, with state pointer at index 1
   (code-export '(rt.objects object-alloc)
                (list (param 0 24) (param 1 32))
                raw-ret)
   ;; inc(fixnum) -> fixnum, hidden state at index 0 to exercise explicit index
   (code-export '(rt.math inc)
                (list (param 0 24) (param 1 32))
                raw-ret)
   ;; noop(boolean) -> void, no state pointer
   (code-export '(rt.test noop)
                (list (param 0 24))
                void-ret)
   ;; data export for kind mismatch
   (make-data-export '(rt.data global) 8 8)))

(define positive
  (make-scheme-boundary-manifest
   (list
    (make-boundary-entry '(rt.objects object-alloc) '(raw) 'raw 1 '(may-gc?))
    (make-boundary-entry '(rt.math inc) '(fixnum) 'fixnum 0 '(may-gc?))
    (make-boundary-entry '(rt.test noop) '(boolean) 'void #f '(leaf)))))

(check-equal? (validate-scheme-boundary-manifest positive) positive)
(check-equal? (boundary-manifest-diagnostics positive exports) '())
(check-equal? (boundary-entry-symbol
               (boundary-entry-find (scheme-boundary-manifest-entries positive)
                                    '(rt.math inc)))
              '(rt.math inc))

;; printable round-trip
(define text (scheme-boundary-manifest->string positive))
(check-equal? (string->scheme-boundary-manifest text) positive)

;; structural negatives
(define (manifest-fail m)
  (with-handlers ([exn:fail? (lambda (e) e)])
    (validate-scheme-boundary-manifest m)
    #f))
(define (entry-fail e)
  (with-handlers ([exn:fail? (lambda (e) e)])
    (validate-boundary-entry e)
    #f))

(check-true (exn? (entry-fail
                   (make-boundary-entry '(rt.math inc) '(void) 'fixnum #f '(leaf)))))
(check-true (exn? (entry-fail
                   (make-boundary-entry '(rt.math inc) '(fixnum) 'bogus #f '(leaf)))))
(check-true (exn? (entry-fail
                   (make-boundary-entry '(rt.math inc) '(fixnum) 'fixnum -1 '(leaf)))))
(check-true (exn? (entry-fail
                   (make-boundary-entry '(rt.math inc) '(fixnum) 'fixnum #f '(leaf may-gc?)))))
(check-true (exn? (entry-fail
                   (make-boundary-entry '(rt.math inc) '(fixnum) 'fixnum #f '()))))
(check-true (exn? (entry-fail
                   (make-boundary-entry '(rt.math inc) '(fixnum) 'fixnum #f '(may-gc?)))))
(define dup-manifest
  (make-scheme-boundary-manifest
   (list (make-boundary-entry '(rt.math inc) '(fixnum) 'fixnum 0 '(may-gc?))
         (make-boundary-entry '(rt.math inc) '(fixnum) 'fixnum 0 '(may-gc?)))))
(check-true (exn? (manifest-fail dup-manifest)))

;; ABI mismatch diagnostics
(define (diag-messages entries)
  (map diagnostic-msg
       (boundary-manifest-diagnostics
        (make-scheme-boundary-manifest entries)
        exports)))

(define (has-diag? entries pattern)
  (for/or ([m (in-list (diag-messages entries))])
    (regexp-match? pattern m)))

(check-true
 (has-diag? (list (make-boundary-entry '(rt.missing fn) '() 'raw #f '(leaf)))
            #rx"no matching rt export"))

(check-true
 (has-diag? (list (make-boundary-entry '(rt.data global) '() 'raw #f '(leaf)))
            #rx"expected code"))

(check-true
 (has-diag? (list (make-boundary-entry '(rt.math inc) '(fixnum fixnum) 'fixnum 0 '(may-gc?)))
            #rx"expects .* rt params"))

(check-true
 (has-diag? (list (make-boundary-entry '(rt.math inc) '(fixnum) 'fixnum 9 '(may-gc?)))
            #rx"out of range"))

(check-true
 (has-diag? (list (make-boundary-entry '(rt.test noop) '(boolean) 'raw #f '(leaf)))
            #rx"ret conversion"))

;; a non-raw8 RT param is rejected regardless of the conversion type
(define narrow-export
  (code-export '(rt.narrow f)
               (list (make-code-abi-param 0 24 'raw 4 4))
               raw-ret))
(define narrow-diags
  (boundary-manifest-diagnostics
   (make-scheme-boundary-manifest
    (list (make-boundary-entry '(rt.narrow f) '(raw) 'raw #f '(leaf))))
   (list narrow-export)))
(define narrow-msg (diagnostic-msg (car narrow-diags)))
(check-true (string-contains? narrow-msg "raw width 8"))
(check-equal? (diagnostic-kind (car narrow-diags)) 'boundary)
(check-equal? (diagnostic-who (car narrow-diags)) 'scheme-boundary)

;; flags are L2 lowering metadata; they do not participate in ABI matching.
(define leaf-no-state
  (make-scheme-boundary-manifest
   (list (make-boundary-entry '(rt.test noop) '(boolean) 'void #f '(leaf)))))
(define stateful-void
  (make-scheme-boundary-manifest
   (list (make-boundary-entry '(rt.test noop) '() 'void 0 '(may-gc?)))))
(check-equal? (boundary-manifest-diagnostics leaf-no-state exports) '())
(check-equal? (boundary-manifest-diagnostics stateful-void exports) '())

(printf "tests/boundary/boundary-manifest: ok\n")
