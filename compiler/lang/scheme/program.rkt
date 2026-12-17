#lang racket/base

;; Scheme multi-module program analysis.
;;
;; Runtime scheme modules are ordered from the shared syntax-level
;; module-graph using the runtime-phase projection.  Each module is analyzed
;; provider-first; `imports.rkt` projects provider value exports (functions and
;; globals) into each importer's `scheme-imports`.  Module cores are combined
;; into one core module with module-qualified labels.

(provide scheme-runtime-module?
         analyze-scheme-program
         scheme-program-analysis?
         scheme-program-analysis-modules
         scheme-program-analysis-core-module
         scheme-program-analysis-entry
         scheme-program-analysis-entry-path
         scheme-program-analysis-start-label)

(require racket/list
         "../../common/api.rkt"
         "../../common/diagnostic.rkt"
         "../../common/error.rkt"
         "../../common/module-graph.rkt"
         "../../core/api.rkt"
         "../../macro/model.rkt"
         "../../macro/accessors.rkt"
         "datum.rkt"
         "declare.rkt"
         "frontend.rkt"
         "imports.rkt"
         "lower.rkt"
         "names.rkt")

(define (has-runtime-form? mm)
  (for/or ([f (in-list (macro-module-syntax mm))])
    (eq? (syntax-head-symbol f) '#%define-values)))

(define (scheme-runtime-module? mm)
  (and mm
       (eq? (macro-module-lang mm) 'scheme)
       (or (has-runtime-form? mm)
           (null? (macro-module-definitions mm)))))

(define (scheme-program-analysis? x)
  (tagged-list? x 'scheme-program-analysis))
(define (make-scheme-program-analysis entry-path modules core entry start-label)
  (list 'scheme-program-analysis
        (list 'entry-path entry-path)
        (list 'modules modules)
        (list 'core-module core)
        (list 'entry entry)
        (list 'start-label start-label)))
(define (scheme-program-analysis-entry-path a) (tagged-field a 'entry-path))
(define (scheme-program-analysis-modules a) (tagged-field a 'modules))
(define (scheme-program-analysis-core-module a) (tagged-field a 'core-module))
(define (scheme-program-analysis-entry a) (tagged-field a 'entry))
(define (scheme-program-analysis-start-label a)
  (tagged-field a 'start-label))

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
;; analysis

(define (module-result-path r) (tagged-field r 'path))
(define (module-result-analysis r) (tagged-field r 'analysis))

(define (combine-core-modules entry-path entry-label results)
  (define globals
    (let loop ([gs (append* (for/list ([r (in-list results)])
                              (core-module-globals
                               (s-analysis-core (module-result-analysis r)))))]
               [seen (make-hash)]
               [acc-rev '()])
      (cond
        [(null? gs) (reverse acc-rev)]
        [else
         (define g (car gs))
         (define label (core-global-label g))
         (if (hash-has-key? seen label)
             (loop (cdr gs) seen acc-rev)
             (begin
               (hash-set! seen label #t)
               (loop (cdr gs) seen (cons g acc-rev))))])))
  (define init-labels
    (for/list ([r (in-list results)]
               #:when (pair? (scheme-declarations-globals
                              (s-analysis-declarations
                               (module-result-analysis r)))))
      (scheme-module-init-label (module-result-path r))))
  (define funs
    (append
     (append* (for/list ([r (in-list results)])
                (core-module-funs (s-analysis-core (module-result-analysis r)))))
     (list (lower-scheme-start-fun entry-label init-labels))))
  (make-core-module entry-path globals funs))

(define (entry-arity-zero? entry-analysis entry)
  (define key (s-entry-key entry))
  (define fd
    (findf (lambda (d) (equal? key (scheme-fun-decl-key d)))
           (scheme-declarations-funs
            (s-analysis-declarations entry-analysis))))
  (and fd (zero? (scheme-fun-decl-arity fd))))

(define (analyze-in-order program order entry-path boundaries scope-world)
  (let loop ([paths order]
             [decls (make-hash)]
             [results-rev '()])
    (cond
      [(null? paths)
       (define results (reverse results-rev))
       (define entry-result
         (findf (lambda (r) (equal? (module-result-path r) entry-path))
                results))
       (define entry-analysis
         (and entry-result (module-result-analysis entry-result)))
       (define entry (and entry-analysis (s-analysis-entry entry-analysis)))
       (cond
         [(not entry)
          (values #f
                  (list (make-diagnostic
                         'scheme-require
                         "entry module has no entry function"
                         entry-path)))]
         [(not (entry-arity-zero? entry-analysis entry))
          (values #f
                  (list (make-diagnostic
                         'scheme-require
                         "entry function must take no parameters"
                         (list 'entry (s-entry-label entry)))))]
         [else
          (define entry-label (s-entry-label entry))
          (values
           (make-scheme-program-analysis
            entry-path
            (for/list ([r (in-list results)])
              (list (module-result-path r) (module-result-analysis r)))
            (combine-core-modules entry-path entry-label results)
            entry
            scheme-start-label)
           '())])]
      [else
       (define path (car paths))
       (define mm (program-module program path))
       (define-values (imports import-diags)
         (with-handlers ([exn:fail?
                          (lambda (e) (values #f (exn->diagnostics e)))])
           (project-scheme-imports mm decls)))
       (cond
         [(pair? import-diags) (values #f import-diags)]
         [else
          (define-values (analysis analysis-diags)
            (analyze-scheme-module mm
                                   #:imports imports
                                   #:boundaries boundaries
                                   #:scope-world scope-world))
          (cond
            [(pair? analysis-diags) (values #f analysis-diags)]
            [else
             (hash-set! decls path (s-analysis-declarations analysis))
             (loop (cdr paths) decls
                   (cons (list 'module-result
                               (list 'path path)
                               (list 'analysis analysis))
                         results-rev))])])])))

(define (analyze-scheme-program program [entry-mod-info #f]
                                #:boundaries [boundaries '()]
                                #:scope-world [scope-world (make-scope-world)])
  (define source-order (macro-program-source-order program))
  (define runtime-paths
    (for/list ([p (in-list source-order)]
               #:when (scheme-runtime-module? (program-module program p)))
      p))
  (define entry-path
    (cond
      [(entry-module? entry-mod-info) (entry-module-path entry-mod-info)]
      [(pair? runtime-paths) (car runtime-paths)]
      [else #f]))
  (define fatal
    (cond
      [(null? runtime-paths)
       (make-diagnostic 'scheme-require
                        "no runtime scheme module found in program"
                        (list 'modules source-order))]
      [(not (and entry-path (member entry-path runtime-paths)))
       (make-diagnostic 'scheme-require
                        "entry module is not a runtime scheme module"
                        (list 'entry-module entry-mod-info
                              'runtime-modules runtime-paths))]
      [else #f]))
  (if fatal
      (values #f (list fatal))
      (let-values ([(order order-diags)
                    (with-handlers
                        ([exn:fail?
                          (lambda (e) (values #f (exn->diagnostics e)))])
                      (values (runtime-order program runtime-paths) '()))])
        (if (pair? order-diags)
            (values #f order-diags)
            (analyze-in-order program order entry-path
                              boundaries scope-world)))))
