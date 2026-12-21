#lang racket/base

;; rt frontend facade over the compilation flow layer.
;;
;; Flow orchestration and data storage live in `frontend-flow.rkt`; this file
;; keeps the small single-module convenience API used by current callers.

(provide analyze-rt-module
         compile-rt-module)

(require "../compiler/common/api.rkt"
         "../compiler/flow/api.rkt"
         "frontend-flow.rkt")

(define (rt-analysis decls raw typed plan core entry-function)
  (list 'rt-analysis
        (list 'declarations decls)
        (list 'raw-module raw)
        (list 'typed-module typed)
        (list 'storage-plan plan)
        (list 'core-module core)
        (list 'entry-function entry-function)))

(define (run-rt-module-flow mm imports entry-module image-init? const-funs
                            scope-world)
  (run-rt-frontend-flow mm
                        #:imports imports
                        #:entry-module entry-module
                        #:image-init? image-init?
                        #:const-funs const-funs
                        #:scope-world scope-world))

(define (analyze-rt-module mm
                           #:imports [imports '()]
                           #:entry-module [entry-module #f]
                           #:image-init? [image-init? #t]
                           #:const-funs [const-funs #f]
                           #:scope-world [scope-world (make-scope-world)])
  (define-values (result diags)
    (run-rt-module-flow mm imports entry-module image-init? const-funs
                        scope-world))
  (if (pair? diags)
      (values #f diags)
      (values (rt-analysis (flow-result-ref result 'declarations)
                           (flow-result-ref result 'raw-module)
                           (flow-result-ref result 'typed-module)
                           (flow-result-ref result 'storage-plan)
                           (flow-result-ref result 'core-module)
                           (flow-result-ref result 'entry-function #f))
              diags)))

(define (compile-rt-module mm
                           #:imports [imports '()]
                           #:entry-module [entry-module #f]
                           #:image-init? [image-init? #t]
                           #:const-funs [const-funs #f]
                           #:scope-world [scope-world (make-scope-world)])
  (define-values (result diags)
    (run-rt-module-flow mm imports entry-module image-init? const-funs
                        scope-world))
  (if (pair? diags)
      (values #f diags)
      (values (flow-result-ref result 'core-module) diags)))
