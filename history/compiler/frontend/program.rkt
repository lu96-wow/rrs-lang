#lang racket/base

;; Unified multi-language frontend program graph.
;;
;; Input is the shared macro-program produced after language-specific reader
;; normalization.  Module language comes from `macro-module-lang` (`rt` or
;; `scheme`); the unified graph records every module node (language, runtime
;; vs macro-only role, runtime dependencies), analyzes each language's runtime
;; modules through its own frontend, and selects one entry function whose
;; world may be `scheme` or `rt`.
;;
;; Shape (printable s-exp):
;;
;;   (frontend-program
;;     (entry (path <module-path>) (language rt|scheme) (label <entry-label>))
;;     (modules (<frontend-module> ...))
;;     (module-graph <module-graph>)
;;     (worlds
;;       (rt (present? b) (core <core-module|()>) (entry (label <label|#>)))
;;       (scheme (present? b) (core <core-module|()>) (entry (label <label|#>)))))
;;
;;   (frontend-module
;;     (path <module-path>)
;;     (language rt|scheme)
;;     (role runtime|macro)
;;     (runtime? b)
;;     (dependencies ((frontend-dep (path <module-path>)
;;                                   (from-language rt|scheme)
;;                                   (to-language rt|scheme)
;;                                   (kind same-world|boundary|unknown)) ...))
;;     (entry? b))
;;
;; Cross-language require is allowed only in the direction scheme -> rt and is
;; marked `boundary`; rt -> scheme require is a frontend diagnostic.

(provide analyze-frontend-program
         frontend-dep? frontend-dep-path frontend-dep-kind
         frontend-dep-from-language frontend-dep-to-language
         frontend-program?
         frontend-program-entry frontend-program-entry-path
         frontend-program-entry-language frontend-program-entry-label
         frontend-program-modules frontend-program-module-graph
         frontend-program-rt-present? frontend-program-rt-core
         frontend-program-rt-entry-label frontend-program-rt-entry-key
         frontend-program-rt-boundaries
         frontend-program-scheme-present? frontend-program-scheme-core
         frontend-program-scheme-entry-label
         frontend-module?
         frontend-module-path frontend-module-language
         frontend-module-role frontend-module-runtime?
         frontend-module-dependencies frontend-module-entry?)

(require racket/list
         "../common/api.rkt"
         "../common/diagnostic.rkt"
         "../common/error.rkt"
         "../common/module-graph.rkt"
         "../macro/model.rkt"
         "../macro/accessors.rkt"
         "../core/api.rkt"
         (only-in "../lang/rt/api.rkt"
                  runtime-module?
                  analyze-rt-program
                  analyze-rt-runtime-program-analysis
                  rt-program-analysis?
                  rt-program-analysis-modules
                  rt-program-analysis-core-module
                  rt-program-analysis-entry-function
                  entry-function-label entry-function-key
                  rt-declarations-boundaries
                  boundary-decl-label boundary-decl-params
                  boundary-decl-ret boundary-decl-flags)
         (only-in "../lang/scheme/api.rkt"
                  scheme-runtime-module?
                  analyze-scheme-program
                  scheme-program-analysis-core-module
                  scheme-program-analysis-entry
                  scheme-program-analysis-start-label
                  s-entry-label))

;; ---------------------------------------------------------------------------
;; shapes

(define (frontend-module? x) (tagged-list? x 'frontend-module))
(define (make-frontend-module path language role runtime? deps entry?)
  (list 'frontend-module
        (list 'path path)
        (list 'language language)
        (list 'role role)
        (list 'runtime? runtime?)
        (list 'dependencies deps)
        (list 'entry? entry?)))
(define (frontend-module-path m) (tagged-field m 'path))
(define (frontend-module-language m) (tagged-field m 'language))
(define (frontend-module-role m) (tagged-field m 'role))
(define (frontend-module-runtime? m) (tagged-field m 'runtime?))
(define (frontend-module-dependencies m) (tagged-field m 'dependencies))
(define (frontend-module-entry? m) (tagged-field m 'entry?))

(define (frontend-dep? x) (tagged-list? x 'frontend-dep))
(define (frontend-dep-path d) (tagged-field d 'path))
(define (frontend-dep-kind d) (tagged-field d 'kind))
(define (frontend-dep-from-language d) (tagged-field d 'from-language))
(define (frontend-dep-to-language d) (tagged-field d 'to-language))
(define (make-frontend-dep path from-language to-language)
  (list 'frontend-dep
        (list 'path path)
        (list 'from-language from-language)
        (list 'to-language to-language)
        (list 'kind (cond
                      [(not (and from-language to-language)) 'unknown]
                      [(eq? from-language to-language) 'same-world]
                      [else 'boundary]))))

(define (frontend-program? x) (tagged-list? x 'frontend-program))
(define (make-frontend-program entry modules module-graph rt-world scheme-world)
  (list 'frontend-program
        (list 'entry entry)
        (list 'modules modules)
        (list 'module-graph module-graph)
        (list 'worlds rt-world scheme-world)))
(define (frontend-program-entry p) (tagged-field p 'entry))
(define (frontend-program-modules p) (tagged-field p 'modules))
(define (frontend-program-module-graph p) (tagged-field p 'module-graph))
(define (frontend-program-entry-path p)
  (tagged-field (frontend-program-entry p) 'path))
(define (frontend-program-entry-language p)
  (tagged-field (frontend-program-entry p) 'language))
(define (frontend-program-entry-label p)
  (tagged-field (frontend-program-entry p) 'label))

(define (world-field p key)
  (tagged-field (tagged-field p 'worlds) key))
(define (frontend-program-rt-present? p)
  (world-field p 'rt-present?))
(define (frontend-program-rt-core p)
  (world-field p 'rt-core))
(define (frontend-program-rt-entry-label p)
  (world-field p 'rt-entry-label))
(define (frontend-program-rt-entry-key p)
  (world-field p 'rt-entry-key))
(define (frontend-program-rt-boundaries p)
  (world-field p 'rt-boundaries))
(define (frontend-program-scheme-present? p)
  (world-field p 'scheme-present?))
(define (frontend-program-scheme-core p)
  (world-field p 'scheme-core))
(define (frontend-program-scheme-entry-label p)
  (world-field p 'scheme-entry-label))

;; ---------------------------------------------------------------------------
;; analysis

(define (module-language mm) (macro-module-lang mm))

(define (module-runtime? mm)
  (case (module-language mm)
    [(rt) (runtime-module? mm)]
    [(scheme) (scheme-runtime-module? mm)]
    [else #f]))

(define (call-with-diagnostics thunk)
  (with-handlers ([exn:fail?
                   (lambda (e) (values #f (exn->diagnostics e)))])
    (thunk)))

(define (runtime-paths-of program lang)
  (for/list ([path (in-list (macro-program-source-order program))]
             #:unless (entry-module? path)
             #:when (let ([mm (program-module program path)])
                      (and mm
                           (eq? (module-language mm) lang)
                           (module-runtime? mm))))
    path))

(define (source-module-paths program)
  (for/list ([path (in-list (macro-program-source-order program))]
             #:unless (entry-module? path)
             #:when (program-module program path))
    path))

(define (language-of-module program path)
  (define mm (and path (program-module program path)))
  (and mm (module-language mm)))

(define (cross-world-edge-diags program)
  (define g (program-module-graph program))
  (define out '())
  (for ([from (in-list (source-module-paths program))])
    (define from-lang (language-of-module program from))
    (for ([to (in-list (module-graph-dependencies g from phase-runtime))])
      (define to-lang (language-of-module program to))
      (when (and from-lang to-lang
                 (not (eq? from-lang to-lang))
                 (not (and (eq? from-lang 'scheme) (eq? to-lang 'rt))))
        (set! out
              (cons
               (make-diagnostic
                'frontend
                (format "cross-world require only supports scheme -> rt: ~a -> ~a"
                        from-lang to-lang)
                (list 'from from 'to to
                      'from-language from-lang 'to-language to-lang))
               out)))))
  (reverse out))

(define (module-dependencies-for program g path)
  (define from-lang (language-of-module program path))
  (for/list ([dep (in-list (module-graph-dependencies g path phase-runtime))])
    (make-frontend-dep dep from-lang (language-of-module program dep))))

(define (rt-provider-decls-of rt-analysis)
  (define table (make-hash))
  (when (rt-program-analysis? rt-analysis)
    (for ([mr (in-list (rt-program-analysis-modules rt-analysis))])
      (define path (car mr))
      (define analysis (cadr mr))
      (define decls (tagged-field analysis 'declarations))
      (when decls (hash-set! table path decls))))
  table)

(define (rt-boundaries-of rt-analysis)
  (define seen (make-hash))
  (define out-rev '())
  (when (rt-program-analysis? rt-analysis)
    (for ([mr (in-list (rt-program-analysis-modules rt-analysis))])
      (define analysis (cadr mr))
      (define decls (tagged-field analysis 'declarations))
      (for ([bd (in-list (rt-declarations-boundaries decls))])
        (define name
          (boundary-label->entry-name (boundary-decl-label bd)))
        (unless (hash-has-key? seen name)
          (hash-set! seen name #t)
          (set! out-rev
                (cons (make-boundary-entry name
                                           (boundary-decl-params bd)
                                           (boundary-decl-ret bd)
                                           (boundary-decl-flags bd))
                      out-rev))))))
  (reverse out-rev))

(define (analyze-frontend-program program [entry-mod-info #f]
                                  #:scope-world [scope-world (make-scope-world)]
                                  #:image-init? [image-init? #f])
  (define source-order (macro-program-source-order program))
  (define runtime-paths
    (for/list ([path (in-list source-order)]
               #:unless (entry-module? path)
               #:when (let ([mm (program-module program path)])
                        (and mm (module-runtime? mm))))
      path))
  (if (null? runtime-paths)
      (values #f
              (list (make-diagnostic 'frontend
                                     "no runtime module found in program"
                                     (list 'modules source-order))))
      (let ([edge-diags (cross-world-edge-diags program)])
        (if (pair? edge-diags)
            (values #f edge-diags)
            (let ()
              (define entry-path
                (cond
                  [(entry-module? entry-mod-info) (entry-module-path entry-mod-info)]
                  [else (car runtime-paths)]))
              (cond
                [(not (member entry-path runtime-paths))
                 (values #f
                         (list (make-diagnostic
                                'frontend
                                "entry module is not a runtime module"
                                (list 'entry-module entry-path
                                      'runtime-modules runtime-paths))))]
                [else
                 (define entry-mm (program-module program entry-path))
                 (define entry-lang (module-language entry-mm))
                 (if (not (memq entry-lang '(rt scheme)))
                     (values #f
                             (list (make-diagnostic
                                    'frontend
                                    (format "unsupported module language: ~a"
                                            entry-lang)
                                    entry-path)))
                     (let ()
                       (define scheme-paths (runtime-paths-of program 'scheme))
                       (define rt-paths (runtime-paths-of program 'rt))
                       ;; Analyze the rt world first so scheme modules can
                       ;; project rt `boundary-export` declarations into their
                       ;; imports and lowering manifests.
                       (define-values (rt-analysis rt-diags)
                         (if (null? rt-paths)
                             (values #f '())
                             (call-with-diagnostics
                              (lambda ()
                                (if (eq? entry-lang 'rt)
                                    (analyze-rt-program
                                     program
                                     (or entry-mod-info
                                         (entry-module entry-path))
                                     #:image-init? image-init?
                                     #:scope-world scope-world)
                                    (analyze-rt-runtime-program-analysis
                                     program
                                     #:image-init? image-init?
                                     #:scope-world scope-world))))))
                       (if (pair? rt-diags)
                           (values #f rt-diags)
                           (let ()
                             (define rt-providers
                               (and rt-analysis
                                    (rt-provider-decls-of rt-analysis)))
                             (define rt-boundaries
                               (if rt-analysis
                                   (rt-boundaries-of rt-analysis)
                                   '()))
                             (define-values (scheme-analysis scheme-diags)
                               (if (null? scheme-paths)
                                   (values #f '())
                                   (call-with-diagnostics
                                    (lambda ()
                                      (analyze-scheme-program
                                       program
                                       (and (eq? entry-lang 'scheme)
                                            (or entry-mod-info
                                                (entry-module entry-path)))
                                       #:rt-providers
                                       (or rt-providers (hash))
                                       #:scope-world scope-world)))))
                             (if (pair? scheme-diags)
                                 (values #f scheme-diags)
                                 (let ()
                                   (define scheme-core
                                     (and scheme-analysis
                                          (scheme-program-analysis-core-module
                                           scheme-analysis)))
                                   (define scheme-user-entry-label
                                     (and scheme-analysis
                                          (let ([e (scheme-program-analysis-entry
                                                    scheme-analysis)])
                                            (and e (s-entry-label e)))))
                                   (define scheme-entry-label
                                     (and scheme-analysis
                                          (scheme-program-analysis-start-label
                                           scheme-analysis)))
                                   (define rt-core
                                     (and rt-analysis
                                          (rt-program-analysis-core-module
                                           rt-analysis)))
                                   (define rt-entry-function
                                     (and rt-analysis
                                          (rt-program-analysis-entry-function
                                           rt-analysis)))
                                   (define rt-entry-label
                                     (and rt-entry-function
                                          (entry-function-label rt-entry-function)))
                                   (define rt-entry-key
                                     (and rt-entry-function
                                          (entry-function-key rt-entry-function)))
                                   (define entry-label
                                     (case entry-lang
                                       [(scheme) scheme-user-entry-label]
                                       [(rt) rt-entry-label]
                                       [else #f]))
                                   (if (not entry-label)
                                       (values #f
                                               (list
                                                (make-diagnostic
                                                 'frontend
                                                 "entry module has no entry function"
                                                 (list 'entry-path entry-path
                                                       'language entry-lang))))
                                       (let ([g (program-module-graph program)])
                                         (define nodes
                                           (for/list ([path (in-list source-order)]
                                                      #:unless (entry-module? path))
                                             (define mm (program-module program path))
                                             (define lang (and mm (module-language mm)))
                                             (define runtime? (and mm (module-runtime? mm)))
                                             (list 'frontend-module
                                                   (list 'path path)
                                                   (list 'language lang)
                                                   (list 'role
                                                         (if runtime? 'runtime 'macro))
                                                   (list 'runtime? (and runtime? #t))
                                                   (list 'dependencies
                                                         (if mm
                                                             (module-dependencies-for
                                                              program g path)
                                                             '()))
                                                   (list 'entry?
                                                         (and (equal? path entry-path)
                                                              #t)))))
                                         (define entry
                                           (list 'entry
                                                 (list 'path entry-path)
                                                 (list 'language entry-lang)
                                                 (list 'label entry-label)))
                                         (define worlds
                                           (list 'worlds
                                                 (list 'rt-present?
                                                       (and (pair? rt-paths) #t))
                                                 (list 'rt-core (or rt-core '()))
                                                 (list 'rt-entry-label rt-entry-label)
                                                 (list 'rt-entry-key rt-entry-key)
                                                 (list 'rt-boundaries rt-boundaries)
                                                 (list 'scheme-present?
                                                       (and (pair? scheme-paths) #t))
                                                 (list 'scheme-core
                                                       (or scheme-core '()))
                                                 (list 'scheme-entry-label
                                                       scheme-entry-label)))
                                         (values
                                          (list 'frontend-program
                                                (list 'entry entry)
                                                (list 'modules nodes)
                                                (list 'module-graph
                                                      (module-graph->datum g))
                                                (list 'worlds worlds))
                                          '())))))))))]))))))
