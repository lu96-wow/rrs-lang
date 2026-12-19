#lang racket/base

;; Multi-module rt program analysis.
;;
;; Runtime modules are ordered from the shared syntax-level module-graph using
;; the value/type (runtime-phase) projection.  Each module is analyzed in
;; provider-first order; `imports.rkt` projects provider value/type exports into
;; each importer's `rt-imports`.  Core modules are then combined into one core
;; module so the existing backend flow can allocate/emit/link cross-module
;; calls and globals with unique module-qualified labels.

(provide runtime-module?
         analyze-rt-program
         analyze-rt-runtime-program
         analyze-rt-runtime-program-analysis
         rt-program-analysis?
         rt-program-analysis-runtime-order
         rt-program-analysis-entry-path
         rt-program-analysis-modules
         rt-program-analysis-core-module
         rt-program-analysis-entry-function)

(require racket/list
         "../../common/api.rkt"
         "../../common/diagnostic.rkt"
         "../../common/error.rkt"
         "../../common/module-graph.rkt"
         "../../macro/model.rkt"
         "../../macro/accessors.rkt"
         "../../core/api.rkt"
         "datum.rkt"
         "frontend.rkt"
         "imports.rkt"
         "optimize/const-fun.rkt"
         "optimize/const-value.rkt")

;; A macro-only module (for example the default syntax module) has no runtime
;; forms and is not part of the runtime module set.
(define runtime-form-heads
  '(define-var define-fun define struct layout-struct))

(define (has-runtime-form? mm)
  (ormap (lambda (f)
           (and (pair? f) (memq (car f) runtime-form-heads) #t))
         (map stx->datum (module-syntax mm))))

;; Pure macro modules (for example the default syntax module) retain macro
;; definitions in the macro-module even though their pure macro forms are gone
;; from language-facing syntax.  Protocol-only modules with no macro
;; definitions (for example a value/type re-export module) are still runtime
;; modules.
(define (runtime-module? mm)
  (and mm
       (eq? (macro-module-lang mm) 'rt)
       (or (has-runtime-form? mm)
           (null? (module-definitions mm)))))

;; ---------------------------------------------------------------------------
;; program analysis data

(define (rt-program-analysis? x) (tagged-list? x 'rt-program-analysis))
(define (make-rt-program-analysis runtime-order entry-path modules
                                  core-module entry-function)
  (list 'rt-program-analysis
        (list 'runtime-order runtime-order)
        (list 'entry-path entry-path)
        (list 'modules modules)
        (list 'core-module core-module)
        (list 'entry-function entry-function)))
(define (rt-program-analysis-runtime-order a) (tagged-field a 'runtime-order))
(define (rt-program-analysis-entry-path a) (tagged-field a 'entry-path))
(define (rt-program-analysis-modules a) (tagged-field a 'modules))
(define (rt-program-analysis-core-module a) (tagged-field a 'core-module))
(define (rt-program-analysis-entry-function a) (tagged-field a 'entry-function))

(define (make-module-result path analysis)
  (list 'module-result
        (list 'path path)
        (list 'analysis analysis)))
(define (module-result-path r) (tagged-field r 'path))
(define (module-result-analysis r) (tagged-field r 'analysis))

;; ---------------------------------------------------------------------------
;; runtime ordering

(define (runtime-order program runtime-paths)
  (define g (program-module-graph program))
  (define runtime-set (make-hash))
  (for ([p (in-list runtime-paths)]) (hash-set! runtime-set p #t))
  (define (runtime-edge? e)
    (and (phase=? phase-runtime (require-edge-phase e))
         (hash-has-key? runtime-set (require-edge-from e))
         (hash-has-key? runtime-set (require-edge-to e))))
  (module-graph-order g runtime-paths #:edge-filter runtime-edge?))

;; ---------------------------------------------------------------------------
;; entry

;; Analyze a set of rt runtime modules (no entry module/function required) and
;; return the full printable analysis (including per-module declarations) so
;; callers such as the unified frontend can project boundary exports.
(define (analyze-rt-runtime-program-analysis program
                                             #:image-init? [image-init? #f]
                                             #:scope-world
                                             [scope-world (make-scope-world)])
  (define source-order (macro-program-source-order program))
  (define runtime-paths
    (for/list ([p (in-list source-order)]
               #:when (runtime-module? (program-module program p)))
      p))
  (if (null? runtime-paths)
      (values #f
              (list (make-diagnostic 'driver
                                     "no runtime module found in program"
                                     (list 'modules source-order))))
      (let-values ([(order order-diags)
                    (with-handlers
                        ([exn:fail?
                          (lambda (e)
                            (values #f (exn->diagnostics e)))])
                      (values (runtime-order program runtime-paths) '()))])
        (if (pair? order-diags)
            (values #f order-diags)
            (analyze-runtime-in-order program order image-init? scope-world)))))

;; Compatibility view returning only the combined rt core module.
(define (analyze-rt-runtime-program program
                                    #:image-init? [image-init? #f]
                                    #:scope-world
                                    [scope-world (make-scope-world)])
  (define-values (analysis diags)
    (analyze-rt-runtime-program-analysis program
                                         #:image-init? image-init?
                                         #:scope-world scope-world))
  (if (pair? diags)
      (values #f diags)
      (values (rt-program-analysis-core-module analysis) '())))

(define (analyze-runtime-in-order program order image-init? scope-world)
  (let loop ([paths order] [decls (make-hash)] [const-funs (make-hash)]
             [const-values (make-hash)] [results-rev '()])
    (cond
      [(null? paths)
       (define results (reverse results-rev))
       (define cores
         (for/list ([r (in-list results)])
           (tagged-field (module-result-analysis r) 'core-module)))
       (define core
         (make-core-module
          'rt-runtime
          (append* (map core-module-globals cores))
          (append* (map core-module-funs cores))))
       (values (make-rt-program-analysis
                order #f
                (for/list ([r (in-list results)])
                  (list (module-result-path r)
                        (module-result-analysis r)))
                core #f)
               '())]
      [else
       (define path (car paths))
       (define mm (program-module program path))
       (define-values (imports import-diags)
         (with-handlers
             ([exn:fail?
               (lambda (e)
                 (values #f (exn->diagnostics e)))])
           (project-rt-imports mm decls)))
       (cond
         [(pair? import-diags) (values #f import-diags)]
         [else
          (define-values (analysis analysis-diags)
            (analyze-rt-module mm
                               #:imports imports
                               #:entry-module #f
                               #:image-init? image-init?
                               #:const-funs const-funs
                               #:const-values const-values
                               #:scope-world scope-world))
          (cond
            [(pair? analysis-diags) (values #f analysis-diags)]
            [else
             (hash-set! decls path (tagged-field analysis 'declarations))
             (merge-constant-funs!
              const-funs
              (collect-constant-funs
               (tagged-field analysis 'typed-module)))
             (merge-constant-values!
              const-values
              (collect-constant-values
               (tagged-field analysis 'typed-module)))
             (loop (cdr paths) decls const-funs const-values
                   (cons (make-module-result path analysis)
                         results-rev))])])])))

(define (analyze-rt-program program
                            [entry-mod-info #f]
                            #:image-init? [image-init? #t]
                            #:scope-world [scope-world (make-scope-world)])
  (define source-order (macro-program-source-order program))
  (define runtime-paths
    (for/list ([p (in-list source-order)]
               #:when (runtime-module? (program-module program p)))
      p))
  (define entry-path
    (cond
      [(entry-module? entry-mod-info) (entry-module-path entry-mod-info)]
      [(pair? runtime-paths) (car runtime-paths)]
      [else #f]))

  (define fatal
    (cond
      [(null? runtime-paths)
       (make-diagnostic 'driver
                        "no runtime module found in program"
                        (list 'modules source-order))]
      [(not (and entry-path (member entry-path runtime-paths)))
       (make-diagnostic 'driver
                        "no runtime entry module found in program"
                        (list 'entry-module entry-mod-info
                              'runtime-modules runtime-paths))]
      [else #f]))

  (if fatal
      (values #f (list fatal))
      (let-values ([(order order-diags)
                    (with-handlers
                        ([exn:fail?
                          (lambda (e)
                            (values #f (exn->diagnostics e)))])
                      (values (runtime-order program runtime-paths) '()))])
        (if (pair? order-diags)
            (values #f order-diags)
            (analyze-in-order program order entry-path image-init? scope-world)))))

(define (analyze-in-order program order entry-path image-init? scope-world)
  (let loop ([paths order]
             [decls (make-hash)]
             [const-funs (make-hash)]
             [const-values (make-hash)]
             [results-rev '()])
    (cond
      [(null? paths)
       ;; Preserve the existing reverse-traversal module merge order.
       (finish-program order entry-path results-rev)]
      [else
       (define path (car paths))
       (define mm (program-module program path))
       (define-values (imports import-diags)
         (with-handlers
             ([exn:fail?
               (lambda (e)
                 (values #f (exn->diagnostics e)))])
           (project-rt-imports mm decls)))
       (cond
         [(pair? import-diags)
          (values #f import-diags)]
         [else
          (define-values (analysis analysis-diags)
            (analyze-rt-module
             mm
             #:imports imports
             #:entry-module
             (and (equal? path entry-path) (entry-module path))
             #:image-init? image-init?
             #:const-funs const-funs
             #:const-values const-values
             #:scope-world scope-world))
          (cond
            [(pair? analysis-diags)
             (values #f analysis-diags)]
            [else
             (hash-set! decls path (tagged-field analysis 'declarations))
             (merge-constant-funs!
              const-funs
              (collect-constant-funs
               (tagged-field analysis 'typed-module)))
             (merge-constant-values!
              const-values
              (collect-constant-values
               (tagged-field analysis 'typed-module)))
             (loop (cdr paths) decls const-funs const-values
                   (cons (make-module-result path analysis) results-rev))])])])))

(define (finish-program order entry-path results)
  (define core-modules
    (for/list ([r (in-list results)])
      (tagged-field (module-result-analysis r) 'core-module)))
  (define globals
    (append* (for/list ([c (in-list core-modules)])
               (core-module-globals c))))
  (define funs
    (append* (for/list ([c (in-list core-modules)])
               (core-module-funs c))))
  (define combined (make-core-module entry-path globals funs))
  (define entry-result
    (findf (lambda (r) (equal? (module-result-path r) entry-path))
           results))
  (define entry-analysis
    (and entry-result (module-result-analysis entry-result)))
  (define entry-function
    (and entry-analysis (tagged-field entry-analysis 'entry-function)))
  (if (not entry-function)
      (values #f
              (list (make-diagnostic
                     'driver
                     "entry module has no entry function"
                     entry-path)))
      (values
       (make-rt-program-analysis
        order entry-path
        (for/list ([r (in-list results)])
          (list (module-result-path r) (module-result-analysis r)))
        combined entry-function)
       '())))
