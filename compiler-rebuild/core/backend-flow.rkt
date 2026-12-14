#lang racket/base

;; Backend flow definitions over the shared compilation flow layer.
;;
;; Stage functions stay pure and only receive the data keys they declare.
;; `pipeline.rkt` remains the public legacy facade that assembles the
;; `backend-result` / `module-backend-result` views.

(provide backend-fun-flow
         backend-module-flow
         run-backend-flow
         run-backend-module-flow)

(require racket/list
         "../flow/api.rkt"
         "ir.rkt"
         "cfg.rkt"
         "liveness.rkt"
         "dce.rkt"
         "weights.rkt"
         "interference.rkt"
         "allocate.rkt"
         "spill.rkt"
         "spill-plan.rkt"
         "materialize.rkt"
         "frame.rkt"
         "emit.rkt"
         "verify.rkt")

(define (single-output key value)
  (list (cons key value)))

(define backend-fun-flow
  (flow
   'backend-fun
   (list
    (flow-stage
     'verify
     '(core-fun)
     '()
     (lambda (inputs options)
       (define fun (flow-data-ref inputs 'core-fun))
       (define diags
         (verify-core (make-core-module 'backend '() (list fun))))
       (if (pair? diags)
           (values #f diags)
           (values '() '()))))

    (flow-stage
     'dce
     '(core-fun)
     '(reduced)
     (lambda (inputs options)
       (values
        (single-output 'reduced
                       (eliminate-dead-pure
                        (flow-data-ref inputs 'core-fun)))
        '())))

    (flow-stage
     'cfg
     '(reduced)
     '(cfg)
     (lambda (inputs options)
       (values
        (single-output 'cfg
                       (build-cfg (flow-data-ref inputs 'reduced)))
        '())))

    (flow-stage
     'liveness
     '(reduced cfg)
     '(live)
     (lambda (inputs options)
       (values
        (single-output 'live
                       (liveness (flow-data-ref inputs 'reduced)
                                 (flow-data-ref inputs 'cfg)))
        '())))

    (flow-stage
     'weights
     '(reduced cfg live)
     '(weights)
     (lambda (inputs options)
       (values
        (single-output 'weights
                       (compute-weights
                        (flow-data-ref inputs 'reduced)
                        (flow-data-ref inputs 'cfg)
                        (flow-data-ref inputs 'live)))
        '())))

    (flow-stage
     'interference
     '(reduced cfg live weights)
     '(ra-problem)
     (lambda (inputs options)
       (values
        (single-output 'ra-problem
                       (interference
                        (flow-data-ref inputs 'reduced)
                        (flow-data-ref inputs 'cfg)
                        (flow-data-ref inputs 'live)
                        (flow-data-ref inputs 'weights)))
        '())))

    (flow-stage
     'allocate
     '(ra-problem)
     '(allocation)
     (lambda (inputs options)
       (define-values (alloc diags)
         (allocate (flow-data-ref inputs 'ra-problem)))
       (if (pair? diags)
           (values #f diags)
           (values (single-output 'allocation alloc) '()))))

    (flow-stage
     'spill
     '(reduced cfg allocation live ra-problem)
     '(spill-map)
     (lambda (inputs options)
       (values
        (single-output
         'spill-map
         (spill-slots (flow-data-ref inputs 'reduced)
                      (flow-data-ref inputs 'cfg)
                      (flow-data-ref inputs 'allocation)
                      (flow-data-ref inputs 'live)
                      (ra-problem-moves
                       (flow-data-ref inputs 'ra-problem))))
        '())))

    (flow-stage
     'spill-plan
     '(reduced cfg live allocation spill-map weights)
     '(spill-plan)
     (lambda (inputs options)
       (values
        (single-output
         'spill-plan
         (build-spill-plan (flow-data-ref inputs 'reduced)
                           (flow-data-ref inputs 'cfg)
                           (flow-data-ref inputs 'live)
                           (flow-data-ref inputs 'allocation)
                           (flow-data-ref inputs 'spill-map)
                           (flow-data-ref inputs 'weights)))
        '())))

    (flow-stage
     'materialize
     '(reduced cfg live allocation spill-map spill-plan)
     '(final)
     (lambda (inputs options)
       (values
        (single-output
         'final
         (materialize-fun (flow-data-ref inputs 'reduced)
                          (flow-data-ref inputs 'cfg)
                          (flow-data-ref inputs 'live)
                          (flow-data-ref inputs 'allocation)
                          (flow-data-ref inputs 'spill-map)
                          (flow-data-ref inputs 'spill-plan)))
        '()))))))

(define (run-backend-flow fun)
  (run-flow backend-fun-flow
            (list (cons 'core-fun fun))))

(define backend-module-flow
  (flow
   'backend-module
   (list
    (flow-stage
     'functions
     '(core-module)
     '(function-results)
     (lambda (inputs options)
       (define module (flow-data-ref inputs 'core-module))
       (define-values (results diags)
         (for/fold ([rs '()] [ds '()])
                   ([fun (in-list (core-module-funs module))])
           (define-values (result result-diags)
             (run-backend-flow fun))
           (values (append rs (list result))
                   (append ds result-diags))))
       (if (pair? diags)
           (values #f diags)
           (values (single-output 'function-results results) '()))))

    (flow-stage
     'final-module
     '(core-module function-results)
     '(final-module)
     (lambda (inputs options)
       (define module (flow-data-ref inputs 'core-module))
       (define results (flow-data-ref inputs 'function-results))
       (define finals
         (for/list ([r (in-list results)])
           (flow-result-ref r 'final)))
       (values
        (single-output 'final-module
                       (make-core-module
                        (core-module-path module)
                        (core-module-globals module)
                        finals))
        '())))

    (flow-stage
     'frame
     '(final-module)
     '(frame-map)
     (lambda (inputs options)
       (values
        (single-output 'frame-map
                       (frame-module
                        (flow-data-ref inputs 'final-module)))
        '())))

    (flow-stage
     'emit
     '(final-module frame-map)
     '(asm)
     (lambda (inputs options)
       (values
        (single-output 'asm
                       (emit-module
                        (flow-data-ref inputs 'final-module)
                        (flow-data-ref inputs 'frame-map)))
        '()))))))

(define (run-backend-module-flow module)
  (run-flow backend-module-flow
            (list (cons 'core-module module))))
