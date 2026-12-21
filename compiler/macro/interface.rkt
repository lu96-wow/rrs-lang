#lang racket/base

;; Macro-only module protocol resolution.
;;
;; `require` / `provide` are mixed at the surface.  These functions take the
;; macro projection of a module protocol form: only macro/phase names are
;; resolved, no other space is inspected, and no "deferred" data is produced.

(provide macro-require-request? macro-require-request
         macro-require-request-form macro-require-request-specs
         macro-require-request-paths macro-require-request-phase
         macro-require-request-origin macro-require-request-replace?
         macro-require-request-form-index
         macro-provide-request? macro-provide-request
         macro-provide-request-form macro-provide-request-specs
         macro-provide-request-phase macro-provide-request-origin
         macro-provide-request-replace? macro-provide-request-form-index
         macro-require-result? macro-require-result
         macro-require-result-imports macro-require-result-bindings
         macro-require-result-effective-defs macro-require-result-requests
         macro-require-result-request-imports
         parse-macro-require-form
         parse-macro-provide-form
         resolve-macro-imports
         resolve-macro-provides)

(require racket/list
         racket/match
         "../common/api.rkt"
         "../common/module-spec.rkt"
         "../common/diagnostic.rkt"
         "model.rkt"
         "binding.rkt"
         "protocol-projection.rkt")

(define (macro-require-request? x) (tagged-list? x 'macro-require-request))
(define (macro-require-request form specs paths phase origin replace? form-index)
  (list 'macro-require-request form specs paths phase origin replace? form-index))
(define (macro-require-request-form x) (list-ref x 1))
(define (macro-require-request-specs x) (list-ref x 2))
(define (macro-require-request-paths x) (list-ref x 3))
(define (macro-require-request-phase x) (list-ref x 4))
(define (macro-require-request-origin x) (list-ref x 5))
(define (macro-require-request-replace? x) (list-ref x 6))
(define (macro-require-request-form-index x) (list-ref x 7))

(define (macro-provide-request? x) (tagged-list? x 'macro-provide-request))
(define (macro-provide-request form specs phase origin replace? form-index)
  (list 'macro-provide-request form specs phase origin replace? form-index))
(define (macro-provide-request-form x) (list-ref x 1))
(define (macro-provide-request-specs x) (list-ref x 2))
(define (macro-provide-request-phase x) (list-ref x 3))
(define (macro-provide-request-origin x) (list-ref x 4))
(define (macro-provide-request-replace? x) (list-ref x 5))
(define (macro-provide-request-form-index x) (list-ref x 6))

(define (macro-require-result? x) (tagged-list? x 'macro-require-result))
(define (macro-require-result imports bindings effective-defs requests request-imports)
  (list 'macro-require-result imports bindings effective-defs requests request-imports))
(define (macro-require-result-imports x) (list-ref x 1))
(define (macro-require-result-bindings x) (list-ref x 2))
(define (macro-require-result-effective-defs x) (list-ref x 3))
(define (macro-require-result-requests x) (list-ref x 4))
(define (macro-require-result-request-imports x) (list-ref x 5))
;; imports         : (listof macro-import)        ; all effective imports
;; bindings        : (listof macro-binding)       ; imported bindings
;; effective-defs  : (listof macro-binding)       ; local defs after replace
;; requests        : (listof macro-require-request), source order
;; request-imports : (listof (listof macro-import)), parallel to requests

(define (require-form-specs form)
  (define d (stx->datum form))
  (unless (and (pair? d) (eq? (car d) 'require))
    (error 'macro-interface "expected a require form: ~a" d))
  (for/list ([s (in-list (cdr d))]) (parse-require-spec s)))

(define (parse-macro-require-form form phase origin replace? form-index)
  (define specs (require-form-specs form))
  (macro-require-request form specs
                         (append* (map require-spec-paths specs))
                         phase origin replace? form-index))

(define (parse-macro-provide-form form phase origin replace? form-index)
  (macro-provide-request form (parse-provide-form form)
                         phase origin replace? form-index))

;; ---------------------------------------------------------------------------
;; imports

(define (same-name-phase? a-name a-phase b-name b-phase)
  (and (eq? a-name b-name) (phase=? a-phase b-phase)))

(define (add-import bindings defs diags binding-entry replace?)
  (define local (macro-binding-name binding-entry))
  (define phase (macro-binding-phase binding-entry))
  (define import-conflict
    (findf (lambda (x)
             (same-name-phase? (macro-binding-name x) (macro-binding-phase x)
                               local phase))
           bindings))
  (define def-conflict
    (findf (lambda (d)
             (same-name-phase? (macro-binding-name d) (macro-binding-phase d)
                               local phase))
           defs))
  (cond
    [(and import-conflict
          (hname=? (macro-binding-hname import-conflict)
                   (macro-binding-hname binding-entry)))
     (values bindings defs diags)]
    [import-conflict
     (if replace?
         (values (append (filter (lambda (x) (not (eq? x import-conflict))) bindings)
                         (list binding-entry))
                 defs diags)
         (values bindings defs
                 (append diags
                         (list (make-diagnostic
                                'require
                                (format "conflicting macro imports for ~a" local)
                                (macro-binding->datum binding-entry))))))]
    [def-conflict
     (if replace?
         (values (append bindings (list binding-entry))
                 (filter (lambda (d) (not (eq? d def-conflict))) defs)
                 diags)
         (values bindings defs
                 (append diags
                         (list (make-diagnostic
                                'require
                                (format "macro import for ~a conflicts with a local definition"
                                        local)
                                (macro-binding->datum binding-entry))))))]
    [else (values (append bindings (list binding-entry)) defs diags)]))

;; resolve-macro-imports :
;;   reqs x interface-db x defs x importer-scope-ids
;;   -> (values macro-require-result)
(define (resolve-macro-imports reqs ifaces defs importer-scope-ids)
  (define (request-spec-items r)
    (append*
     (for/list ([spec (in-list (macro-require-request-specs r))])
       (require-spec-items spec (macro-require-request-phase r)))))

  (define (project-for-path r path iface)
    (define exports (macro-interface-exports iface))
    (for/fold ([imports '()] [diags '()])
              ([item (in-list (request-spec-items r))])
      (define spec (cdr item))
      (define phase (car item))
      (define spec-paths (require-spec-paths spec))
      (define relevant?
        (or (null? spec-paths) (ormap (lambda (p) (equal? p path)) spec-paths)))
      (cond
        [relevant?
         (define-values (projected-imports projection-diags)
           (macro-require-projection spec exports phase path))
         (values (append imports projected-imports) (append diags projection-diags))]
        [else (values imports diags)])))

  (define (install-imports r path imports bindings defs diags request-imports)
    (define-values (projected pdiags)
      (project-for-path r path (hash-ref ifaces path)))
    (for/fold ([imports (append imports projected)]
               [bindings bindings]
               [defs defs]
               [diags (append diags pdiags)]
               [request-imports (append request-imports projected)])
              ([import (in-list projected)])
      (define binding-entry
        (macro-binding (macro-import-kind import)
                       (macro-import-phase import)
                       (macro-import-hname import)
                       (macro-import-name import)
                       importer-scope-ids
                       (macro-require-request-form-index r)
                       'imported
                       path))
      (define-values (bindings* defs* diags*)
        (add-import bindings defs diags binding-entry
                    (macro-require-request-replace? r)))
      (values imports bindings* defs* diags* request-imports)))

  (define (do-request r imports bindings defs diags request-imports)
    (for/fold ([imports imports] [bindings bindings] [defs defs] [diags diags]
               [request-imports request-imports])
              ([path (in-list (macro-require-request-paths r))])
      (define iface (hash-ref ifaces path #f))
      (cond
        [iface (install-imports r path imports bindings defs diags request-imports)]
        [else
         (values imports bindings defs
                 (append diags
                         (list (make-diagnostic
                                'require
                                (format "unknown module path: ~a" path)
                                (stx->datum (macro-require-request-form r)))))
                 request-imports)])))

  (define-values (imports bindings effective-defs request-imports diags)
    (for/fold ([imports '()] [bindings '()] [defs defs]
               [request-imports '()] [diags '()])
              ([r (in-list reqs)])
      (define-values (imports* bindings* defs* diags* imports-for-request)
        (do-request r imports bindings defs diags '()))
      (values imports* bindings* defs*
              (append request-imports (list imports-for-request))
              diags*)))
  (values (macro-require-result imports bindings effective-defs
                                reqs request-imports)
          diags))

;; ---------------------------------------------------------------------------
;; exports

(define (put-export exports diags e replace?)
  (define conflict
    (findf (lambda (x)
             (same-name-phase? (macro-export-name x) (macro-export-phase x)
                               (macro-export-name e) (macro-export-phase e)))
           exports))
  (cond
    [(not conflict) (values (append exports (list e)) diags)]
    [(hname=? (macro-export-hname conflict) (macro-export-hname e))
     (values exports diags)]
    [replace?
     (values (append (filter (lambda (x) (not (eq? x conflict))) exports)
                     (list e))
             diags)]
    [else
     (values exports
             (append diags
                     (list (make-diagnostic
                            'provide
                            (format "conflicting macro exports for ~a"
                                    (macro-export-name e))
                            (macro-export->datum e)))))]))

;; resolve-macro-provides :
;;   reqs x defs x imports -> (values exports diagnostics)
(define (resolve-macro-provides reqs defs imports)
  (for/fold ([exports '()] [diags '()]) ([r (in-list reqs)])
    (define-values (projected-exports projection-diags)
      (macro-provide-projection
       (macro-provide-request-specs r)
       (macro-provide-request-phase r)
       defs imports))
    (for/fold ([exports exports] [diags (append diags projection-diags)])
              ([e (in-list projected-exports)])
      (put-export exports diags e (macro-provide-request-replace? r)))))

