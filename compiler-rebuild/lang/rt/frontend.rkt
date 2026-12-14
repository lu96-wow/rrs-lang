#lang racket/base

;; rt frontend facade over the compilation flow layer.
;;
;; Flow orchestration and data storage live in `frontend-flow.rkt`; this file
;; keeps the small single-module convenience API used by current callers.

(provide analyze-rt-module
         compile-rt-module)

(require racket/list
         "../../common/diagnostic.rkt"
         "../../flow/api.rkt"
         "frontend-flow.rkt")

(define (rt-analysis decls raw typed plan core)
  (list 'rt-analysis
        (list 'declarations decls)
        (list 'raw-module raw)
        (list 'typed-module typed)
        (list 'storage-plan plan)
        (list 'core-module core)))

(define (analyze-rt-module mm #:imports [imports '()]
                                  #:entry [entry 'main]
                                  #:image-init? [image-init? #t])
  (define-values (result diags)
    (run-rt-frontend-flow mm
                          #:imports imports
                          #:entry entry
                          #:image-init? image-init?))
  (if (pair? diags)
      (values #f diags)
      (values (rt-analysis (flow-result-ref result 'declarations)
                           (flow-result-ref result 'raw-module)
                           (flow-result-ref result 'typed-module)
                           (flow-result-ref result 'storage-plan)
                           (flow-result-ref result 'core-module))
              diags)))

(define (compile-rt-module mm #:imports [imports '()]
                                   #:entry [entry 'main]
                                   #:image-init? [image-init? #t])
  (define-values (result diags)
    (run-rt-frontend-flow mm
                          #:imports imports
                          #:entry entry
                          #:image-init? image-init?))
  (if (pair? diags)
      (values #f diags)
      (values (flow-result-ref result 'core-module) diags)))
