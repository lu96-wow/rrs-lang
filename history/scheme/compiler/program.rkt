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
         "../../rt/compiler/common/api.rkt"
         "../../rt/compiler/common/diagnostic.rkt"
         "../../rt/compiler/common/error.rkt"
         "../../rt/compiler/common/module-graph.rkt"
         "../../rt/compiler/core/api.rkt"
         "../../rt/compiler/macro/model.rkt"
         "../../rt/compiler/macro/accessors.rkt"
         "boundary/manifest.rkt"
         "datum.rkt"
         "declare.rkt"
         "frontend.rkt"
         "imports.rkt"
         "lower.rkt"
         "names.rkt")

(define (has-runtime-form? mm)
  (for/or ([f (in-list (macro-module-syntax mm))])
    (memq (syntax-head-symbol f) '(#%define-values #%define-struct))))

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
(define (module-result-core r)
  (s-analysis-core (module-result-analysis r)))

(define (merge-module-globals results)
  ;; Modules share runtime/control globals by label; keep the first occurrence
  ;; in provider-first module order.
  (let loop ([gs (append* (for/list ([r (in-list results)])
                            (core-module-globals (module-result-core r))))]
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

(define (module-has-init? r)
  (define init-label (scheme-module-init-label (module-result-path r)))
  (for/or ([f (in-list (core-module-funs (module-result-core r)))])
    (equal? init-label (core-fun-label f))))

(define (module-init-labels results)
  (for/list ([r (in-list results)]
             #:when (module-has-init? r))
    (scheme-module-init-label (module-result-path r))))

(define (rt-provider-entries provider)
  (cond
    [(scheme-boundary-manifest? provider)
     (validate-scheme-boundary-manifest provider)
     (scheme-boundary-manifest-entries provider)]
    [(list? provider)
     (for/list ([e (in-list provider)]) (validate-boundary-entry e))]
    [else
     (raise-arguments-error 'scheme-program
                            "rt provider must be a boundary manifest or entry list"
                            "provider" provider)]))

(define (boundaries-from-rt-providers rt-providers)
  (define seen (make-hash))
  (define out-rev '())
  (for ([(path provider) (in-hash rt-providers)])
    (for ([be (in-list (rt-provider-entries provider))])
      (define chain (link-label->chain (boundary-entry-symbol be)))
      (define key (format "~s" chain))
      (unless (hash-has-key? seen key)
        (hash-set! seen key #t)
        (set! out-rev (cons be out-rev)))))
  (reverse out-rev))

(define (combine-core-modules entry-path entry-label results boundaries)
  (define globals (merge-module-globals results))
  (define init-labels (module-init-labels results))
  (define funs
    (append
     (append* (for/list ([r (in-list results)])
                (core-module-funs (module-result-core r))))
     (list (lower-scheme-start-fun
            entry-label init-labels
            #:boundaries boundaries))))
  (make-core-module entry-path globals funs))

(define (entry-arity-zero? entry-analysis entry)
  (define key (s-entry-key entry))
  (define fd
    (findf (lambda (d) (equal? key (scheme-fun-decl-key d)))
           (scheme-declarations-funs
            (s-analysis-declarations entry-analysis))))
  (and fd (zero? (scheme-fun-decl-arity fd))))

(define (analyze-in-order program order entry-path scope-world rt-providers)
  (define boundaries (boundaries-from-rt-providers rt-providers))
  ;; Phase 1: declare+parse every module provider-first so the complete
  ;; program-wide set of first-class function references is known before any
  ;; module is lowered.  This lets provider modules materialize cached closure
  ;; globals even when only an importer uses the function as a value.
  (define-values (prepared decls prep-diags)
    (let loop ([paths order]
               [decls (make-hash)]
               [prepared-rev '()]
               [next-type-code 32])
      (cond
        [(null? paths)
         (values (reverse prepared-rev) decls '())]
        [else
         (define path (car paths))
         (define mm (program-module program path))
         (define-values (imports import-diags)
           (with-handlers ([exn:fail?
                            (lambda (e) (values #f (exn->diagnostics e)))])
             (project-scheme-imports mm decls #:rt-providers rt-providers)))
         (cond
           [(pair? import-diags)
            (values '() decls import-diags)]
           [else
            (define-values (this-decls raw pdiags)
              (prepare-scheme-module mm
                                     #:imports imports
                                     #:scope-world scope-world
                                     #:type-code-start next-type-code))
            (cond
              [(pair? pdiags)
               (values '() decls pdiags)]
              [else
               (define type-decls (scheme-declarations-types this-decls))
               (define next-code
                 (if (null? type-decls)
                     next-type-code
                     (add1 (apply max
                                  (map scheme-record-decl-type-code type-decls)))))
               (hash-set! decls path this-decls)
               (loop (cdr paths) decls
                     (cons (list path this-decls raw) prepared-rev)
                     next-code)])])])))
  (cond
    [(pair? prep-diags) (values #f prep-diags)]
    [else
     ;; Program-wide function labels referenced as values.
     (define fun-value-labels
       (let ([tbl (make-hash)])
         (for ([p (in-list prepared)])
           (for ([label (in-list (scheme-module-fun-value-labels (caddr p)))])
             (hash-set! tbl label #t)))
         tbl))
     ;; Phase 2: lower modules in the same provider-first order.
     (define-values (results lower-diags)
       (let loop ([ps prepared] [results-rev '()])
         (cond
           [(null? ps) (values (reverse results-rev) '())]
           [else
            (define path (car (car ps)))
            (define this-decls (cadr (car ps)))
            (define raw (caddr (car ps)))
            (define-values (core ldiags)
              (lower-scheme-module raw
                                   #:boundaries boundaries
                                   #:fun-value-labels fun-value-labels))
            (cond
              [(pair? ldiags) (values '() ldiags)]
              [else
               (define analysis
                 (make-s-analysis this-decls raw core
                                  (scheme-declarations-entry this-decls)))
               (loop (cdr ps)
                     (cons (list 'module-result
                                 (list 'path path)
                                 (list 'analysis analysis))
                           results-rev))])])))
     (cond
       [(pair? lower-diags) (values #f lower-diags)]
       [else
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
             (combine-core-modules entry-path entry-label results boundaries)
             entry
             scheme-start-label)
            '())])])]))

(define (analyze-scheme-program program [entry-mod-info #f]
                                #:rt-providers [rt-providers (hash)]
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
                              scope-world rt-providers)))))
