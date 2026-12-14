#lang racket/base

;; Pure backend pipeline over hand-written core IR:
;;
;;   core fun -> cfg -> live-info -> ra-problem -> allocation
;;            -> spill-map -> final core fun
;;
;; Each intermediate value is printable s-exp.  The result keeps them together
;; so tests/drivers can golden any stage without hidden state.

(provide run-backend run-module-backend)

(require racket/list
         "../common/diagnostic.rkt"
         "ir.rkt"
         "cfg.rkt"
         "liveness.rkt"
         "interference.rkt"
         "allocate.rkt"
         "spill.rkt"
         "materialize.rkt"
         "frame.rkt"
         "emit.rkt"
         "verify.rkt")

(define (result final cfg live problem alloc spill diags)
  (list 'backend-result
        (list 'final final)
        (list 'cfg cfg)
        (list 'live live)
        (list 'ra-problem problem)
        (list 'allocation alloc)
        (list 'spill-map spill)
        (list 'diagnostics (map diagnostic->datum diags))))

(define (run-backend fun)
  (define core-diags
    (verify-core (make-core-module 'backend '() (list fun))))
  (cond
    [(pair? core-diags)
     (result #f #f #f #f #f #f core-diags)]
    [else
     (define cfg (build-cfg fun))
     (define live (liveness fun cfg))
     (define problem (interference fun live))
     (define-values (alloc diags) (allocate problem))
     (define spill (spill-slots fun alloc live))
     (define final
       (and (null? diags)
            (materialize-fun fun live alloc spill)))
     (result final cfg live problem alloc spill diags)]))


;; Whole-module composition: every fun goes through RA/materialize, then the
;; final module gets one frame map and one asm datum.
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
