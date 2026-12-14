#lang racket/base

;; Exact macro projections over the shared module protocol syntax.
;;
;; Given the provider's macro interface, the macro frontend knows exactly which
;; names are macros.  It never records "deferred" names and never guesses about
;; value/type/label spaces.

(provide macro-require-projection
         macro-provide-projection
         assemble-macro-interface)

(require racket/list
         racket/match
         "../common/api.rkt"
         "../common/module-spec.rkt"
         "../common/diagnostic.rkt"
         "model.rkt")

;; ---------------------------------------------------------------------------
;; require projection

;; spec     : require-spec
;; exports  : (listof macro-export)
;; phase    : named phase symbol
;; source   : module-path
;; -> (values (listof macro-import) (listof diagnostic))
(define (macro-require-projection spec exports phase source)
  (cond
    [(req-for-phase? spec)
     (define target (req-for-phase-phase spec))
     (for/fold ([imports '()] [diags '()])
               ([inner (in-list (req-for-phase-specs spec))])
       (define paths (require-spec-paths inner))
       (cond
         [(or (null? paths) (for/or ([p (in-list paths)]) (equal? p source)))
          (define-values (is ds)
            (macro-require-projection inner exports target source))
          (values (append imports is) (append diags ds))]
         [else (values imports diags)]))]
    [else
     (define entries
       (for/list ([e (in-list exports)])
         (list (macro-export-name e) 'macro e)))
     (define-values (selected missing) (resolve-require-spec spec entries))

     (define imports
       (for/list ([x (in-list selected)]
                  #:when (phase=? phase (macro-export-phase (caddr x))))
         (define e (caddr x))
         (macro-import (car x) (macro-export-kind e) (macro-export-hname e)
                       phase source)))

     (define phase-diags
       (for/list ([x (in-list selected)]
                  #:when (and (cadddr x)
                              (not (phase=? phase (macro-export-phase (caddr x))))))
         (define e (caddr x))
         (make-diagnostic
          'require
          (format "phase mismatch for macro ~a: expected ~a, got ~a"
                  (car x) phase (macro-export-phase e))
          (macro-export->datum e))))

     (define missing-diags
       (for/list ([n (in-list missing)]
                  #:when (eq? (name-spec-space n) 'macro))
         (make-diagnostic
          'require
          (format "no such macro export: ~a" (name-spec-name n))
          (name-spec->datum n))))

     (values imports (append missing-diags phase-diags))]))

;; ---------------------------------------------------------------------------
;; provide projection

;; specs   : (listof provide-spec)
;; phase   : named phase symbol
;; defs    : (listof macro-binding)     ; local definitions
;; imports : (listof macro-binding)     ; imported bindings
;; -> (values (listof macro-export) (listof diagnostic))
(define (macro-provide-projection specs phase defs imports)
  (define (bindings-at phase*)
    (append
     (for/list ([b (in-list defs)]
                #:when (phase=? phase* (macro-binding-phase b)))
       b)
     (for/list ([b (in-list imports)]
                #:when (phase=? phase* (macro-binding-phase b)))
       b)))

  (define (lookup name phase*)
    (for/first ([b (in-list (bindings-at phase*))]
                #:when (eq? (macro-binding-name b) name))
      b))

  (define (binding->export b)
    (macro-export (macro-binding-name b)
                  (macro-binding-kind b)
                  (macro-binding-hname b)
                  (macro-binding-phase b)
                  (if (eq? (macro-binding-origin b) 'imported) 'imported 'defined)))

  (define (provide-id-name id)
    (if (stx? id) (stx-e id) id))

  (define (materialize spec phase*)
    (cond
      [(provide-name? spec)
       (define space (provide-name-space spec))
       (define name (provide-id-name (provide-name-id spec)))
       (cond
         [(and space (not (eq? space 'macro)))
          ;; not a macro projection
          (values '() '())]
         [else
          (define b (lookup name phase*))
          (cond
            [b (values (list (binding->export b)) '())]
            [(eq? space 'macro)
             (values '() (list (make-diagnostic
                                'provide
                                (format "undefined macro export: ~a" name)
                                (provide-spec->datum spec))))]
            [else (values '() '())])])]

      [(provide-all-defined? spec)
       (values
        (for/list ([b (in-list defs)]
                   #:when (phase=? phase* (macro-binding-phase b)))
          (binding->export b))
        '())]

      [(provide-all-from? spec)
       (define wanted (provide-all-from-paths spec))
       (define (wanted-source? p)
         (or (null? wanted) (ormap (lambda (x) (equal? x p)) wanted)))
       (values
        (for/list ([b (in-list imports)]
                   #:when (and (phase=? phase* (macro-binding-phase b))
                               (wanted-source? (macro-binding-source-path b))))
          (binding->export b))
        '())]

      [(provide-rename? spec)
       (for/fold ([exports '()] [diags '()])
                 ([pr (in-list (provide-rename-pairs spec))])
         (define-values (es ds) (materialize (car pr) phase*))
         (define new-name (provide-id-name (cadr pr)))
         (values (append exports
                         (for/list ([e (in-list es)])
                           (macro-export new-name
                                         (macro-export-kind e)
                                         (macro-export-hname e)
                                         (macro-export-phase e)
                                         (macro-export-origin e))))
                 (append diags ds)))]

      [(provide-prefix? spec)
       (for/fold ([exports '()] [diags '()])
                 ([sub (in-list (provide-prefix-specs spec))])
         (define-values (es ds) (materialize sub phase*))
         (values (append exports
                         (for/list ([e (in-list es)])
                           (macro-export
                            (string->symbol
                             (format "~a~a"
                                     (provide-prefix-prefix spec)
                                     (macro-export-name e)))
                            (macro-export-kind e)
                            (macro-export-hname e)
                            (macro-export-phase e)
                            (macro-export-origin e))))
                 (append diags ds)))]

      [(provide-except? spec)
       (define-values (es ds) (materialize (provide-except-inner spec) phase*))
       ;; A bare name excludes every space; an explicit non-macro selector does
       ;; not affect the macro projection.
       (define drop
         (for/list ([n (in-list (provide-except-names spec))]
                    #:when (let ([sp (name-spec-space n)])
                             (or (not sp) (eq? sp 'macro))))
           (name-spec-name n)))
       (values (for/list ([e (in-list es)]
                          #:unless (memq (macro-export-name e) drop))
                 e)
               ds)]

      [(provide-for-phase? spec)
       (for/fold ([exports '()] [diags '()])
                 ([sub (in-list (provide-for-phase-specs spec))])
         (define-values (es ds)
           (materialize sub (provide-for-phase-phase spec)))
         (values (append exports es) (append diags ds)))]

      [else (values '() (list (make-diagnostic 'provide "bad provide spec" spec)))]))

  (for/fold ([exports '()] [diags '()]) ([spec (in-list specs)])
    (define-values (es ds) (materialize spec phase))
    (values (append exports es) (append diags ds))))

(define (assemble-macro-interface path lang exports imports)
  (macro-interface path lang exports imports))
