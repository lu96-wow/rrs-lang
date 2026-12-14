#lang racket/base

;; rt backend main pipeline.
;;
;;   core fun
;;     -> eliminate-dead-pure        dce.rkt
;;     -> build-cfg                  cfg.rkt
;;     -> liveness                   liveness.rkt   (live-info: block live sets,
;;                                                    barrier sites, call-live, dead-pure)
;;     -> compute-weights            weights.rkt    (ref / save / explicit weighted moves)
;;     -> interference               interference.rkt (ra-problem: conflicts, forced, moves)
;;     -> allocate                   allocate.rkt   (allocation: colors, spilled, forced)
;;     -> spill-slots                spill.rkt      (spill-map: home slots + remat)
;;     -> build-spill-plan           spill-plan.rkt (register segments / barrier plan)
;;     -> materialize-fun            materialize.rkt (planned load/store rewrite)
;;     -> final core fun
;;
;; Every intermediate is printable s-exp data.  The pipeline is a pure function
;; of the input function; no stage keeps hidden state across runs.
;;
;; Module pipeline adds only cross-function composition:
;;   final funs -> frame-module -> emit-module -> asm

(provide run-backend run-module-backend)

(require racket/list
         "../common/diagnostic.rkt"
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
  (define core-diags
    (verify-core (make-core-module 'backend '() (list fun))))
  (cond
    [(pair? core-diags) (empty-backend-result core-diags)]
    [else
     ;; Stage 1: dead pure-instruction elimination to fixed point.
     (define reduced (eliminate-dead-pure fun))
     ;; Stage 2: CFG + liveness + weights (all read-only analysis data).
     (define cfg (build-cfg reduced))
     (define live (liveness reduced cfg))
     (define weights (compute-weights reduced cfg live))
     ;; Stage 3: interference graph and graph-colouring allocation.
     (define problem (interference reduced cfg live weights))
     (define-values (alloc alloc-diags) (allocate problem))
     ;; Stage 4: home-slot assignment, register-segment plan, materialization.
     (define spill (spill-slots reduced cfg alloc live (ra-problem-moves problem)))
     (define plan (and (null? alloc-diags)
                       (build-spill-plan reduced cfg live alloc spill weights)))
     (define final
       (and (null? alloc-diags)
            (materialize-fun reduced cfg live alloc spill plan)))
     (backend-result final cfg live weights problem alloc spill plan alloc-diags)]))

;; Whole-module composition: every function goes through the full pipeline,
;; then the final module gets one frame map and one asm datum.
(define (run-module-backend module)
  (define results (for/list ([f (in-list (core-module-funs module))])
                    (run-backend f)))
  (define diags
    (append* (for/list ([r (in-list results)])
               (cadr (assq 'diagnostics (cdr r))))))
  (cond
    [(pair? diags)
     (list 'module-backend-result
           (list 'final #f)
           (list 'frame-map #f)
           (list 'asm #f)
           (list 'diagnostics diags))]
    [else
     (define finals
       (for/list ([r (in-list results)])
         (cadr (assq 'final (cdr r)))))
     (define final-module
       (make-core-module (core-module-path module)
                         (core-module-globals module)
                         finals))
     (define frame-map (frame-module final-module))
     (define asm (emit-module final-module frame-map))
     (list 'module-backend-result
           (list 'final final-module)
           (list 'frame-map frame-map)
           (list 'asm asm)
           (list 'diagnostics '()))]))
