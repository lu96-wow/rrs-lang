#lang racket/base

;; rt backend facade over the compilation flow layer.
;;
;; Stage order and data slicing are declared in `backend-flow.rkt`; this file
;; preserves the existing `run-backend` / `run-module-backend` result views for
;; current callers and tests.

(provide run-backend run-module-backend)

(require racket/list
         "../common/diagnostic.rkt"
         "../flow/api.rkt"
         "ir.rkt"
         "backend-flow.rkt")

(define (backend-result final cfg live weights problem alloc spill plan diags)
  (list 'backend-result
        (list 'final final)
        (list 'cfg cfg)
        (list 'live live)
        (list 'weights weights)
        (list 'ra-problem problem)
        (list 'allocation alloc)
        (list 'spill-map spill)
        (list 'spill-plan plan)
        (list 'diagnostics (map diagnostic->datum diags))))

(define (empty-backend-result diags)
  (backend-result #f #f #f #f #f #f #f #f diags))

(define (run-backend fun)
  (define-values (result diags) (run-backend-flow fun))
  (backend-result (flow-result-ref result 'final #f)
                  (flow-result-ref result 'cfg #f)
                  (flow-result-ref result 'live #f)
                  (flow-result-ref result 'weights #f)
                  (flow-result-ref result 'ra-problem #f)
                  (flow-result-ref result 'allocation #f)
                  (flow-result-ref result 'spill-map #f)
                  (flow-result-ref result 'spill-plan #f)
                  diags))

;; Whole-module composition lives in the backend flow; this facade preserves
;; the legacy result shape.
(define (run-module-backend module)
  (define-values (result diags) (run-backend-module-flow module))
  (if (pair? diags)
      (list 'module-backend-result
            (list 'final #f)
            (list 'frame-map #f)
            (list 'asm #f)
            (list 'diagnostics (map diagnostic->datum diags)))
      (list 'module-backend-result
            (list 'final (flow-result-ref result 'final-module))
            (list 'frame-map (flow-result-ref result 'frame-map))
            (list 'asm (flow-result-ref result 'asm))
            (list 'diagnostics '()))))
