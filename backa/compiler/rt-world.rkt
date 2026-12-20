#lang racket/base

;; Shared rt-world backend/artifact builder.
;;
;; `scheme-driver.rkt` uses this to build the rt half of a scheme image, and
;; `driver.rkt` uses the same path for rt-entry images.  Keeping one builder
;; prevents the two top-level drivers from drifting in section shape or helper
;; stripping.

(provide compile-rt-core-to-world)

(require racket/list
         "common/api.rkt"
         "common/error.rkt"
         "flow/api.rkt"
         "core/api.rkt")

(define (strip-shared-base-helpers items)
  ;; rt-only emission ends with the shared base helpers
  ;; (underflow_entry / stack-fault).  When combined with scheme code the
  ;; scheme module emission supplies the same helpers plus scheme-trap, so keep
  ;; only one copy.
  (let loop ([xs items] [acc '()])
    (cond
      [(null? xs) (reverse acc)]
      [(and (asm-label? (car xs))
            (eq? (asm-label-name (car xs)) 'underflow_entry))
       (reverse acc)]
      [else (loop (cdr xs) (cons (car xs) acc))])))

(define (non-empty-section? s)
  (pair? (section-items s)))

;; Returns:
;;   rt-final, rt-frame-map, rt-asm, rt-sections, rt-code-items
;; `rt-code-items` is what was placed in the rt-text section.  Pass
;; #:strip-helpers? #f for a standalone rt image (which needs the shared
;; underflow/stack-fault helpers); keep the default for combined images.
(define (compile-rt-core-to-world rt-core
                                  #:strip-helpers? [strip-helpers? #t])
  (if (not rt-core)
      (values #f #f #f '() '())
      (let* ([rt-backend
              (let-values ([(flow diags)
                            (run-backend-module-flow rt-core)])
                (when (pair? diags) (raise-diagnostics! diags))
                flow)]
             [rt-final (flow-result-ref rt-backend 'final-module)]
             [rt-fm (flow-result-ref rt-backend 'frame-map)]
             [rt-asm (flow-result-ref rt-backend 'asm)]
             [all-items (asm-items rt-asm)]
             [rt-code (if strip-helpers?
                          (strip-shared-base-helpers all-items)
                          all-items)]
             [rt-sections
              (filter
               non-empty-section?
               (list
                (make-section 'rt-text 'code 4 rt-code)
                (make-section 'rt-data 'data 8
                              (emit-module-globals rt-final))
                (make-section 'rt-rodata 'data 8
                              (emit-module-metadata rt-final rt-fm))))])
        (values rt-final rt-fm rt-asm rt-sections rt-code))))
