#lang racket/base

;; Generic raw artifact linker (v1 whole-program merge).
;;
;; The linker merges section item streams and rejects duplicate symbols.  It
;; never interprets rt types/macros; it only concatenates raw asm/data/bss
;; streams and feeds the result to the RV64 layout/encode adapter.

(provide link-raw-artifacts
         link-raw-artifacts->asm
         link-raw-artifact->asm
         link-raw-artifacts->image
         link-raw-artifacts->image/source-map)

(require racket/list
         racket/vector
         "../../common/api.rkt"
         "../../lang/rt/diagnostic.rkt"
         "artifact.rkt"
         "asm.rkt"
         "../rv64-prelayout/image.rkt")

(define (link-error fmt . args)
  (rt-error 'rt-link (apply format fmt args)
            (origin 'rt-link 'artifact #f)))

(define (label-key label)
  (if (list? label) label (list label)))

(define (link-raw-artifacts artifacts)
  (unless (and (list? artifacts) (pair? artifacts))
    (raise-argument-error 'link-raw-artifacts "non-empty list of raw-artifacts"
                          artifacts))
  (for ([a (in-list artifacts)])
    (unless (raw-artifact? a)
      (raise-argument-error 'link-raw-artifacts "raw-artifact?" a)))
  ;; All artifacts in one image must share the target profile and format.
  (define fmt (raw-artifact-format-version (car artifacts)))
  (define prof (raw-artifact-target-profile (car artifacts)))
  (for ([a (in-list artifacts)])
    (unless (eq? (raw-artifact-format-version a) fmt)
      (link-error "artifact format mismatch: ~s vs ~s"
             (raw-artifact-format-version a) fmt))
    (unless (equal? (raw-artifact-target-profile a) prof)
      (link-error "artifact target profile mismatch")))
  ;; Duplicate label detection across all sections.
  (define seen (make-hash))
  (for ([a (in-list artifacts)]
        [ai (in-naturals)])
    (for ([sym (in-list (raw-artifact-symbols a))])
      (define k (label-key (raw-symbol-label sym)))
      (when (hash-has-key? seen k)
        (link-error "duplicate symbol ~a across artifacts ~a and ~a"
               k (hash-ref seen k) ai))
      (hash-set! seen k ai)))
  (raw-artifact
   fmt prof
   (raw-artifact-entry (car artifacts))
   (append* (for/list ([a (in-list artifacts)]) (raw-artifact-code-items a)))
   (append* (for/list ([a (in-list artifacts)]) (raw-artifact-defined-code-labels a)))
   (append* (for/list ([a (in-list artifacts)]) (raw-artifact-rodata-rich-data a)))
   (append* (for/list ([a (in-list artifacts)]) (raw-artifact-rodata-labels a)))
   (append* (for/list ([a (in-list artifacts)]) (raw-artifact-data-rich-data a)))
   (append* (for/list ([a (in-list artifacts)]) (raw-artifact-data-labels a)))
   (append* (for/list ([a (in-list artifacts)]) (raw-artifact-bss-items a)))
   (append* (for/list ([a (in-list artifacts)]) (raw-artifact-bss-labels a)))
   (append* (for/list ([a (in-list artifacts)]) (raw-artifact-symbols a)))
   (append* (for/list ([a (in-list artifacts)]) (raw-artifact-relocations a)))
   (append* (for/list ([a (in-list artifacts)]) (raw-artifact-module-inits a)))
   (list->vector
    (append* (for/list ([a (in-list artifacts)])
                (vector->list (raw-artifact-source-map a)))))))

(define (link-raw-artifact->asm artifact)
  (link-raw-artifacts->asm (list artifact)))

(define (link-raw-artifacts->asm artifacts)
  (define linked (link-raw-artifacts artifacts))
  (asm-program (raw-artifact-code-items linked)
               (raw-artifact-rodata-rich-data linked)
               (raw-artifact-defined-code-labels linked)
               (raw-artifact-rodata-labels linked)
               (raw-artifact-data-rich-data linked)
               (raw-artifact-data-labels linked)
               (raw-artifact-bss-items linked)
               (raw-artifact-bss-labels linked)
               (raw-artifact-source-map linked)))

(define (link-raw-artifacts->image artifacts)
  (prelayout-image-bytes (link-raw-artifacts->asm artifacts)))

(define (link-raw-artifacts->image/source-map artifacts)
  (prelayout-image-result (link-raw-artifacts->asm artifacts)))
