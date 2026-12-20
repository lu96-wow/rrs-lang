#lang racket/base

;; Scheme runtime helper ABI manifest tests:
;;   - printable L2 shape + structural validation;
;;   - one deterministic entry per built-in helper used by lowering;
;;   - authoritative lookup for object/number/hash/symbol helper calls.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/list
         racket/runtime-path
         racket/string
         "../../../rt/compiler/core/link-contract.rkt"
         "../../compiler/boundary/manifest.rkt"
         "../../compiler/boundary/helpers.rkt")

(define m (scheme-runtime-helper-manifest))
(check-not-false (validate-scheme-runtime-helper-manifest))
(define entries (scheme-runtime-helper-entries))
(check-equal? (length entries) 105)
(check-equal? (length (remove-duplicates
                       (map (lambda (e) (link-label->chain (boundary-entry-symbol e)))
                            entries)))
              105)

;; Round-trip through the shared L2 printable contract.
(check-equal? (string->scheme-boundary-manifest
               (scheme-boundary-manifest->string m))
              m)

;; Spot checks for representative conversions/state-param/flags.
(define object-alloc (runtime-helper-find 'scheme.objects/object-alloc))
(check-equal? (boundary-entry-args object-alloc) '(raw))
(check-equal? (boundary-entry-ret object-alloc) 'raw)
(check-equal? (boundary-entry-state-param object-alloc) 1)
(check-equal? (boundary-entry-flags object-alloc) '(may-gc?))
(check-equal? (runtime-helper-find '(scheme.objects object-alloc)) object-alloc)

(define int-cmp (runtime-helper-find 'scheme.numbers/int-cmp))
(check-equal? (boundary-entry-args int-cmp) '(raw raw raw))
(check-equal? (boundary-entry-ret int-cmp) 'boolean)
(check-equal? (boundary-entry-state-param int-cmp) #f)
(check-equal? (boundary-entry-flags int-cmp) '(leaf))

(define bytes-ref (runtime-helper-find 'scheme.objects/bytes-ref))
(check-equal? (boundary-entry-args bytes-ref) '(raw fixnum))
(check-equal? (boundary-entry-ret bytes-ref) 'fixnum)

(define hash-put (runtime-helper-find 'scheme.hash/hash-put-raw))
(check-equal? (boundary-entry-args hash-put) '(raw raw raw raw))
(check-equal? (boundary-entry-ret hash-put) 'void)

;; Every built-in helper literal appearing in lowering must resolve, and every
;; manifest entry must be referenced by lowering (no stale table rows).
(define-runtime-path here ".")
(define lower-dir (build-path here 'up 'up "compiler" "lower"))
(define found-symbols
  (append*
   (for/list ([f (in-list (directory-list lower-dir #:build? #t))]
              #:when (and (file-exists? f)
                          (regexp-match? #rx"[.]rkt$" (path->string f))))
     (for/list ([m (in-list (regexp-match*
                             #px"'scheme\\.[a-z-]+/[a-zA-Z0-9_?!+-]+"
                             (file->string f)))])
       (string->symbol (substring m 1))))))
(define found-table (for/hash ([s (in-list found-symbols)]) (values s #t)))

(for ([s (in-hash-keys found-table)])
  (check-not-false (runtime-helper-find s)
                   (format "lowering uses unregistered runtime helper ~a" s)))
(for ([e (in-list entries)])
  (define chain (link-label->chain (boundary-entry-symbol e)))
  (define slash (string->symbol (format "~a/~a" (car chain) (cadr chain))))
  (check-true (hash-has-key? found-table slash)
              (format "runtime helper manifest entry unused by lowering: ~a"
                      chain)))

(printf "tests/boundary/helper-manifest: ok\n")
