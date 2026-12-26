#lang racket/base

;; Flat image assembly for a pre-relaxed/lowered asm-program.
;;
;; Control transfers are already final long/short forms produced before
;; register allocation.  This flow validates them, then runs
;; layout/check/bind-labels/encode without any post-RA relax pass.

(provide rv64-image-bytes
         rv64-image-result
         prelayout-image-bytes
         prelayout-image-result)

(require racket/list
         "../../abi/api.rkt"
         "../../common/api.rkt"
         "../../lang/rt/diagnostic.rkt"
         "asm.rkt"
         "metadata.rkt"
         "target.rkt"
         "../../../refs/racket-s-compiler/riscv/riscv-compiler/api.rkt")

(define current-image-loc (make-parameter #f))

(define (image-error fmt . args)
  (rt-error 'rt-image (apply format fmt args)
            (or (current-image-loc)
                (origin 'rt-image 'image #f))))

(define rv64-target target-rv64-base)

;; The code is already relaxed and lowered; validate it and run the remaining
;; external layout/check/bind/encode stages.
(define validated-stages
  '(flatten lower-code validate layout check bind-labels encode))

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
    (let* ([labels (asm-program-defined-labels asm)]
           [rt-boot (for/first ([l (in-list labels)]
                                #:when (equal? (normalize-path l) '(rt_boot)))
                      (normalize-path l))])
      (cond
        [rt-boot rt-boot]
        [(and (pair? labels) (normalize-path (car labels)))
         (normalize-path (car labels))]
        [else '(rt_boot)])))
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
  (define ctx
    (with-handlers ([exn:fail?
                     (lambda (e)
                       (image-error "RV64 layout/encode failed: ~a"
                                    (exn-message e)))])
      (run-flow rv64-target validated-stages seeds)))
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

;; Compatibility aliases for the staged pre-RA implementation names.
(define prelayout-image-bytes rv64-image-bytes)
(define prelayout-image-result rv64-image-result)
