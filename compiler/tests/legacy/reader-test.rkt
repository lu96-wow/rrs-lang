#lang racket/base

;; tests/legacy/reader-test.rkt — the reader layer output is core s-exp.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         "../../common/api.rkt"
         "../../spec/reader/reader.rkt"
         "../../spec/reader/example.rkt")

;; ---------------------------------------------------------------------------
;; sugar becomes reserved #% forms; no char/string/bytes/vector datum remains

(define (core-datum-of stx) (core->datum (stx->datum stx)))

(check-equal? (core-datum-of rt-quote-nil) '())
(check-equal? (core-datum-of rt-quote-x) '(#%quote x))
(check-equal? (core-datum-of rt-quote-list) '(#%quote (1 2)))
(check-equal? (core-datum-of rt-char-A) '(#%utf8 A))
(check-equal? (core-datum-of rt-char-wow) '(#%utf8 wow))
(check-equal? (core-datum-of rt-string-abc) '(#%string 97 98 99))
(check-equal? (core-datum-of rt-vector-12) '(#%vector 1 2))
(check-equal? (core-datum-of rt-bytes-12) '(#%bytes 1 2))

;; ---------------------------------------------------------------------------
;; the same raw token, a different language table

(check-equal? (core-datum-of scheme-quote-nil) '())
(check-equal? (core-datum-of scheme-char-A) '(#%char A))
(check-equal? (core-datum-of scheme-char-wow) '(#%char wow))
(check-equal? (core-datum-of scheme-string-abc) '(#%string 97 98 99))

;; the syntax spine is empty-list terminated; stx->datum is only a host view
(define (stx-tail s n)
  (if (zero? n) s (stx-tail (cdr (stx-e s)) (sub1 n))))
(check-true (syntax-nil? rt-quote-nil))
(check-true (syntax-nil? (stx-tail rt-quote-list 2)))
(check-true (syntax-nil? (stx-tail (cadr (stx->list rt-quote-list)) 2)))
(check-equal? (stx->datum rt-quote-nil) '())

;; ---------------------------------------------------------------------------
;; core datum alphabet

(check-true (core-datum? 'x))
(check-true (core-datum? 42))
(check-true (core-datum? #t))
(check-true (core-datum? 'nil))
;; standard Lisp list: ends in nil
(check-true (core-datum? (cons 1 (cons 2 'nil))))
;; a host proper list ends in '(), not nil, so it is not a core datum
(check-false (core-datum? '(1 2)))
(check-false (core-datum? "abc"))
(check-false (core-datum? #\A))
(check-false (core-datum? #(1 2)))
(check-false (core-datum? #"\1\2"))

;; ---------------------------------------------------------------------------
;; srcloc follows the surface token

(check-equal? (stx-srcloc rt-char-A) (srcloc "sample" 8 10))
(check-equal? (stx-srcloc (car (stx-e rt-char-A))) (srcloc "sample" 8 10))
(check-equal? (stx-srcloc (car (stx-e rt-char-wow))) (srcloc "sample" 8 14))

;; ---------------------------------------------------------------------------
;; reader spec and injected requires are data

(check-equal? (reader-spec->datum rt-reader-spec)
              '(reader-spec rt
                 (heads #%quote #%quasiquote #%unquote #%unquote-splicing
                        #%utf8 #%string #%bytes #%vector)
                 (inject-requires (rt-syntax))))
(check-equal? (reader-spec-inject-requires rt-reader-spec) '(rt-syntax))
(check-equal? (reader-spec-inject-requires scheme-reader-spec) '(scheme-syntax))

(printf "tests/legacy/reader: ok\n")
