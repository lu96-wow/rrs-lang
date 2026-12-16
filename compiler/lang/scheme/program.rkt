#lang racket/base

;; Scheme program analysis (v1: one runtime module plus macro-only modules).
;;
;; Multi-module runtime require/provide projection is a later stage; v1 rejects
;; more than one runtime module with a clear diagnostic.

(provide scheme-runtime-module?
         analyze-scheme-program
         scheme-program-analysis?
         scheme-program-analysis-modules
         scheme-program-analysis-core-module
         scheme-program-analysis-entry
         scheme-program-analysis-entry-path)

(require racket/list
         "../../common/api.rkt"
         "../../common/diagnostic.rkt"
         "../../common/error.rkt"
         "../../macro/model.rkt"
         "../../macro/accessors.rkt"
         "datum.rkt"
         "declare.rkt"
         "frontend.rkt")

(define (has-runtime-form? mm)
  (for/or ([f (in-list (macro-module-syntax mm))])
    (eq? (syntax-head-symbol f) '#%define-values)))

(define (scheme-runtime-module? mm)
  (and mm
       (or (has-runtime-form? mm)
           (null? (macro-module-definitions mm)))))

(define (scheme-program-analysis? x)
  (tagged-list? x 'scheme-program-analysis))
(define (make-scheme-program-analysis entry-path modules core entry)
  (list 'scheme-program-analysis
        (list 'entry-path entry-path)
        (list 'modules modules)
        (list 'core-module core)
        (list 'entry entry)))
(define (scheme-program-analysis-entry-path a) (tagged-field a 'entry-path))
(define (scheme-program-analysis-modules a) (tagged-field a 'modules))
(define (scheme-program-analysis-core-module a) (tagged-field a 'core-module))
(define (scheme-program-analysis-entry a) (tagged-field a 'entry))

(define (analyze-scheme-program program [entry-mod-info #f]
                                #:scope-world [scope-world (make-scope-world)])
  (define source-order (macro-program-source-order program))
  (define runtime-paths
    (for/list ([p (in-list source-order)]
               #:when (scheme-runtime-module? (program-module program p)))
      p))
  (cond
    [(null? runtime-paths)
     (values #f
             (list (make-diagnostic 'driver
                                    "no runtime scheme module found in program"
                                    (list 'modules source-order))))]
    [(> (length runtime-paths) 1)
     (values #f
             (list (make-diagnostic
                    'driver
                    "multi-module scheme programs are not implemented yet"
                    (list 'runtime-modules runtime-paths))))]
    [else
     (define path (car runtime-paths))
     (define entry-path
       (if (entry-module? entry-mod-info)
           (entry-module-path entry-mod-info)
           path))
     (cond
       [(not (equal? entry-path path))
        (values #f
                (list (make-diagnostic
                       'driver
                       "entry module is not the runtime scheme module"
                       (list 'entry-path entry-path 'runtime-path path))))]
       [else
        (define mm (program-module program path))
        (define-values (analysis diags)
          (analyze-scheme-module mm #:scope-world scope-world))
        (if (pair? diags)
            (values #f diags)
            (values
             (make-scheme-program-analysis
              path
              (list (list path analysis))
              (s-analysis-core analysis)
              (s-analysis-entry analysis))
             '()))])]))
