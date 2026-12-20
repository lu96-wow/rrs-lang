#lang racket/base

;; Profile-driven backend flow.
;;
;; A flow is assembled from the generic pass sequence plus profile hooks.
;; All stage data remains printable s-exp; callbacks are compile-time profile
;; configuration and never enter flow data.

(provide run-backend-flow/profile
         run-backend-module-flow/profile)

(require racket/list
         "../flow/api.rkt"
         "profile.rkt"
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

(define (make-backend-fun-flow profile)
  (define pipe (backend-profile-pipeline profile))
  (flow
   'backend-fun
   (append
    (list
     (flow-stage
      'verify
      '(core-fun)
      '()
      (lambda (inputs options)
        (define fun (flow-data-ref inputs 'core-fun))
        (define diags
          (verify-core/profile profile
                               (make-core-module 'backend '() (list fun))))
        (if (pair? diags)
            (values #f diags)
            (values '() '()))))

     (flow-stage
      'dce
      '(core-fun)
      '(reduced)
      (lambda (inputs options)
        (values
         (flow-output 'reduced
                      (eliminate-dead-pure/profile
                       profile
                       (flow-data-ref inputs 'core-fun)))
         '())))

     (flow-stage
      'cfg
      '(reduced)
      '(cfg)
      (lambda (inputs options)
        (values
         (flow-output 'cfg
                      (build-cfg (flow-data-ref inputs 'reduced)))
         '())))

     (flow-stage
      'liveness
      '(reduced cfg)
      '(live-info)
      (lambda (inputs options)
        (values
         (flow-output 'live-info
                      (liveness/profile profile
                                        (flow-data-ref inputs 'reduced)
                                        (flow-data-ref inputs 'cfg)))
         '())))

     (flow-stage
      'weights
      '(reduced cfg live-info)
      '(weights)
      (lambda (inputs options)
        (values
         (flow-output 'weights
                      (compute-weights/profile
                       profile
                       (flow-data-ref inputs 'reduced)
                       (flow-data-ref inputs 'cfg)
                       (flow-data-ref inputs 'live-info)))
         '())))

     (flow-stage
      'interference
      '(reduced cfg live-info weights)
      '(ra-problem)
      (lambda (inputs options)
        (values
         (flow-output 'ra-problem
                      (interference/profile
                       profile
                       (flow-data-ref inputs 'reduced)
                       (flow-data-ref inputs 'cfg)
                       (flow-data-ref inputs 'live-info)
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
            (values (flow-output 'allocation alloc) '()))))

     (flow-stage
      'spill
      '(reduced cfg allocation live-info ra-problem)
      '(spill-map)
      (lambda (inputs options)
        (values
         (flow-output
          'spill-map
          (spill-slots/profile
           profile
           (flow-data-ref inputs 'reduced)
           (flow-data-ref inputs 'cfg)
           (flow-data-ref inputs 'allocation)
           (flow-data-ref inputs 'live-info)
           (ra-problem-moves (flow-data-ref inputs 'ra-problem))))
         '())))

     (flow-stage
      'spill-plan
      '(reduced cfg live-info allocation spill-map weights)
      '(spill-plan)
      (lambda (inputs options)
        (values
         (flow-output
          'spill-plan
          (build-spill-plan/profile
           profile
           (flow-data-ref inputs 'reduced)
           (flow-data-ref inputs 'cfg)
           (flow-data-ref inputs 'live-info)
           (flow-data-ref inputs 'allocation)
           (flow-data-ref inputs 'spill-map)
           (flow-data-ref inputs 'weights)))
         '())))

     (flow-stage
      'materialize
      '(reduced cfg live-info allocation spill-map spill-plan)
      '(final)
      (lambda (inputs options)
        (values
         (flow-output
          'final
          (materialize-fun/profile
           profile
           (flow-data-ref inputs 'reduced)
           (flow-data-ref inputs 'cfg)
           (flow-data-ref inputs 'live-info)
           (flow-data-ref inputs 'allocation)
           (flow-data-ref inputs 'spill-map)
           (flow-data-ref inputs 'spill-plan)))
         '()))))
    (pipeline-profile-extra-fun-stages pipe))))

(define (run-backend-flow/profile profile fun)
  (run-flow (make-backend-fun-flow profile)
            (list (cons 'core-fun fun))))

(define (make-backend-module-flow profile)
  (define pipe (backend-profile-pipeline profile))
  (define emit-requires
    (remove-duplicates
     (append '(final-module frame-map)
             (pipeline-profile-emit-requires pipe))))
  (flow
   'backend-module
   (append
    (list
     (flow-stage
      'functions
      '(core-module)
      '(function-results)
      (lambda (inputs options)
        (define module (flow-data-ref inputs 'core-module))
        (define fun-flow (make-backend-fun-flow profile))
        (define-values (results-rev diags)
          (for/fold ([rs '()] [ds '()])
                    ([fun (in-list (core-module-funs module))])
            (define-values (result result-diags)
              (run-flow fun-flow (list (cons 'core-fun fun))))
            (values (cons result rs)
                    (append ds result-diags))))
        (if (pair? diags)
            (values #f diags)
            (values (flow-output 'function-results (reverse results-rev)) '()))))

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
         (flow-output 'final-module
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
         (flow-output 'frame-map
                      ((pipeline-profile-frame-stage pipe)
                       profile
                       (flow-data-ref inputs 'final-module)))
         '()))))
    (pipeline-profile-extra-module-stages pipe)
    (list
     (flow-stage
      'emit
      emit-requires
      '(asm)
      (lambda (inputs options)
        (values
         (flow-output
          'asm
          ((pipeline-profile-emit-stage pipe) profile inputs options))
         '())))))))

(define (run-backend-module-flow/profile profile module
                                          #:options [options '()])
  (run-flow (make-backend-module-flow profile)
            (list (cons 'core-module module))
            #:options options))
