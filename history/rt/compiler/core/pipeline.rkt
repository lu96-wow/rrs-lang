#lang racket/base

;; Legacy result views over the profile-driven backend flow.

(provide run-backend/profile run-module-backend/profile)

(require "../common/diagnostic.rkt"
         "../flow/api.rkt"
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

(define (run-backend/profile profile fun)
  (define-values (result diags) (run-backend-flow/profile profile fun))
  (backend-result (flow-result-ref result 'final #f)
                  (flow-result-ref result 'cfg #f)
                  (flow-result-ref result 'live-info #f)
                  (flow-result-ref result 'weights #f)
                  (flow-result-ref result 'ra-problem #f)
                  (flow-result-ref result 'allocation #f)
                  (flow-result-ref result 'spill-map #f)
                  (flow-result-ref result 'spill-plan #f)
                  diags))

(define (run-module-backend/profile profile module
                                     #:options [options '()])
  (define-values (result diags)
    (run-backend-module-flow/profile profile module #:options options))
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
