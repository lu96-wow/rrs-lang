#lang racket/base

;; RV64 flat image assembly from an asm-program.
;;
;; Segment map: code, rodata, data, hole bss.  The external riscv-compiler
;; performs flatten/lower-code/validate/layout/check/bind-labels/encode; this
;; module owns the platform addresses and flattens materialized segments into
;; one little-endian flat image starting at code-start.

(provide rv64-image-bytes
         rv64-image-result)

(require racket/list
         "../../abi/api.rkt"
         "../../common/api.rkt"
         "../../lang/rt/diagnostic.rkt"
         "asm.rkt"
         "metadata.rkt"
         "target.rkt"
         "relax.rkt"
         "../../../refs/racket-s-compiler/riscv/riscv-compiler/api.rkt")

(define current-image-loc (make-parameter #f))

(define (image-error fmt . args)
  (rt-error 'rt-image (apply format fmt args)
            (or (current-image-loc)
                (origin 'rt-image 'image #f))))

(define rv64-target target-rv64-base)

;; Frontend-facing stages run first; control-transfer relaxation then chooses
;; the final short/medium/long forms on the validated code, and the external
;; layout/check/bind/encode stages validate the relaxed final code.
(define pre-relax-stages
  '(flatten lower-code validate))

(define post-relax-stages
  '(layout check bind-labels encode))

(define (build-segments build)
  (filter (lambda (x) (and (pair? x) (eq? (car x) 'segment))) (cdr build)))

(define (segment-field seg key)
  (define p (assoc key (cdr seg)))
  (and p (cadr p)))

(define (place-clause seg labels)
  (if (null? labels)
      '()
      (list (cons 'place (cons seg labels)))))

(define (rv64-image-bytes asm)
  (define-values (bytes _source-map) (rv64-image-result asm))
  bytes)

(define (rv64-image-result asm)
  (unless (asm-program? asm)
    (image-error "expected asm-program, got ~s" asm))
  (define program-items (asm-program-program-items asm))
  (define rodata-items (expand-data (asm-program-rich-data asm)))
  (define data-items* (expand-data (asm-program-data-rich-data asm)))
  (define bss-items (asm-program-bss-items asm))
  (define all-data-items (append rodata-items data-items* bss-items))
  (define code-start rv64-image-code-start)
  (define code-end rv64-image-code-end)
  (define rodata-start rv64-image-rodata-start)
  (define rodata-end rv64-image-rodata-end)
  (define data-start rv64-image-data-start)
  (define data-end rv64-image-data-end)
  (define bss-start rv64-image-bss-start)
  (define bss-end rv64-image-bss-end)
  ;; The code-segment anchor is language-neutral: prefer the historical rt
  ;; boot label when present, otherwise use the first defined code label (for
  ;; example sc_boot from the scheme backend).
  (define code-anchor
    (let ([labels (asm-program-defined-labels asm)])
      (cond
        [(memq 'rt_boot labels) 'rt_boot]
        [(and (pair? labels) (pair? (car labels))) (car labels)]
        [(and (pair? labels) (symbol? (car labels))) (car labels)]
        [else 'rt_boot])))
  (define layout-spec
    `((origin ,code-start)
      (segments
       (segment (name c) (kind code)
                (start ,code-start) (end ,code-end) (align 16))
       (segment (name rodata) (kind data)
                (start ,rodata-start) (end ,rodata-end) (align 8))
       (segment (name data) (kind data)
                (start ,data-start) (end ,data-end) (align 8))
       (segment (name bss) (kind hole)
                (start ,bss-start) (end ,bss-end) (align 8)))
      (place c ,code-anchor)
      ,@(place-clause 'rodata (asm-program-rodata-labels asm))
      ,@(place-clause 'data (asm-program-data-labels asm))
      ,@(place-clause 'bss (asm-program-bss-labels asm))))
  (define seeds
    (list (cons 'program-items program-items)
          (cons 'data-items all-data-items)
          (cons 'layout-spec layout-spec)))
  (define ctx0
    (with-handlers ([exn:fail?
                     (lambda (e)
                       (image-error "RV64 layout/encode failed: ~a"
                                    (exn-message e)))])
      (run-flow rv64-target pre-relax-stages seeds)))
  ;; Relaxation runs on validated code before layout/check.  Its `externs`
  ;; input uses the same normalized row format as layout-program.
  (define relaxed-code
    (with-handlers ([exn:fail?
                     (lambda (e)
                       (image-error "RV64 branch relaxation failed: ~a"
                                    (exn-message e)))])
      (relax-code rv64-target
                  (flow-value ctx0 'code)
                  (flow-value ctx0 'data-items)
                  layout-spec
                  (extern-rows (hash-ref ctx0 'externs '()))
                  #:scratch (rv64-relax-scratch-register))))
  (hash-set! ctx0 'code relaxed-code)
  (define ctx
    (with-handlers ([exn:fail?
                     (lambda (e)
                       (image-error "RV64 layout/encode failed: ~a"
                                    (exn-message e)))])
      (run-flow rv64-target post-relax-stages ctx0)))
  (define build
    (with-handlers ([exn:fail?
                     (lambda (e)
                       (image-error "RV64 build extraction failed: ~a"
                                    (exn-message e)))])
      (flow-value ctx 'build)))

  ;; Flatten materialized segments (c / rodata / data) into one little-endian
  ;; flat image starting at code-start.  Hole/bss contributes no file bytes
  ;; and relies on zero-initialized RAM.
  (define materialized
    (for/list ([seg (in-list (build-segments build))]
               #:when (member (segment-field seg 'name) '(c rodata data)))
      (define bytes (segment-field seg 'bytes))
      (define start (segment-field seg 'start))
      (define b (cond
                  [(bytes? bytes) bytes]
                  [(list? bytes) (apply bytes bytes)]
                  [else (image-error "bad segment bytes: ~s" bytes)]))
      (list (segment-field seg 'name) start b)))
  (define top
    (for/fold ([end code-start]) ([m (in-list materialized)])
      (define start (cadr m))
      (define len (bytes-length (caddr m)))
      (if (positive? len)
          (max end (+ start len))
          end)))
  (define out (make-bytes (- top code-start) 0))
  (for ([m (in-list materialized)])
    (define start (cadr m))
    (define bs (caddr m))
    (when (> (bytes-length bs) 0)
      (bytes-copy! out (- start code-start) bs)))
  ;; Resolve code-map anchor labels to absolute addresses in the flat image.
  (define bound (flow-value ctx 'bound-layout))
  (define symbols (layout-symbols bound))
  (define resolved-map
    (for/vector ([e (in-vector (asm-program-source-map asm))])
      (define anchor (source-map-entry-anchor e))
      (define row (symbol-row symbols (list anchor)))
      (define address
        (cond
          [row (symbol-address row)]
          [else
           (parameterize ([current-image-loc (source-map-entry-loc e)])
             (image-error "missing source-map anchor symbol: ~a"
                          anchor))]))
      (resolved-source-map-entry address
                                 (source-map-entry-function e)
                                 (source-map-entry-block e)
                                 (source-map-entry-item e)
                                 (source-map-entry-loc e))))
  (values out resolved-map))
