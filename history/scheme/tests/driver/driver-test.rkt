#lang racket/base

;; Scheme driver + two-world L3 composition test:
;;   - source -> scheme/rt worlds -> image-plan -> image;
;;   - deterministic sections/symbols/bytes across compilations;
;;   - independently built world artifacts compose to the same image.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/file
         racket/path
         "../../../rt/compiler/common/api.rkt"
         "../../../rt/compiler/core/api.rkt"
         "../../compiler/api.rkt")

(define src
  "(module m scheme
     (define (main) 42))")

(define expected (scheme-tag-fixnum 42))
(define c1 (compile-scheme-source src 'm #:expected expected))
(define c2 (compile-scheme-source src 'm #:expected expected))
(check-equal? (scheme-compilation-entry c1) '(m main))
(check-equal? (verify-core (scheme-compilation-core-module c1)) '())
(define image (scheme-compilation-image c1))
(define image2 (scheme-compilation-image c2))
(check-equal? (image->bytes image) (image->bytes image2))

(define names (map car (image-segments image)))
(for ([n (in-list '(boot scheme-text rt-text scheme-data scheme-rodata
                    boundary-rodata world-context rt-stack rt-arena
                    scheme-stack-arena scheme-snapshot-arena
                    scheme-heap-a scheme-heap-b scheme-runtime-state))])
  (check-true (and (memq n names) #t) (format "missing image section ~a" n)))

(define symbols (image-symbols image))
(for ([label (in-list '((scheme-boot) (__scheme-start) (init-desc)
                        (world-context) (scheme-runtime-state)
                        (scheme-code-map) (scheme-global-roots)))])
  (check-not-false (assoc label symbols)
                   (format "missing image symbol ~a" label)))

;; Independently compiled artifacts compose through the public L3 image plan.
(define-values (scheme-world rt-world)
  (compile-scheme-source-worlds src 'm #:expected expected))
(check-true (world-artifact? scheme-world))
(check-true (world-artifact? rt-world))
(check-equal? (world-artifact-world scheme-world) 'scheme)
(check-equal? (world-artifact-world rt-world) 'rt)
(define plan (scheme-world-image-plan scheme-world rt-world '__scheme-start))
(define composed (compose-scheme-worlds scheme-world rt-world '__scheme-start))
(check-equal? (image->bytes composed) (image->bytes image))

;; Artifact serialization round-trip.
(define tmpdir
  (build-path (find-system-path 'temp-dir) "lang-scheme-driver-test.world"))
(call-with-output-file tmpdir #:exists 'replace
  (lambda (out) (display (world-artifact->string scheme-world) out)))
(check-equal? (string->world-artifact (file->string tmpdir)) scheme-world)
(delete-file tmpdir)

(printf "tests/driver/driver: ok\n")
