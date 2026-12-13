#lang racket/base

;; Exact macro projections over the shared module protocol syntax.
;;
;; Given the provider's macro interface, the macro frontend knows exactly which
;; names are macros.  It never records "deferred" names and never guesses about
;; value/type/label spaces.

(provide macro-require-projection
         macro-provide-projection
         macro-require-projection-from-form
         macro-provide-projection-from-form
         assemble-macro-interface)

(require racket/list
         racket/match
         "../common/api.rkt"
         "../common/module-spec.rkt"
         "diagnostic.rkt"
         "macro-model.rkt")

;; ---------------------------------------------------------------------------
;; require projection

;; spec     : require-spec
;; exports  : (listof macro-export)
;; phase    : 0 | 1
;; source   : module-path
;; -> (values (listof macro-import) (listof diagnostic))
(define (macro-require-projection spec exports phase source)
  (define entries
    (for/list ([e (in-list exports)])
      (list (macro-export-name e) 'macro e)))
  (define-values (selected missing) (resolve-require-spec spec entries))

  (define imports
    (for/list ([x (in-list selected)]
               #:when (= phase (macro-export-phase (caddr x))))
      (define e (caddr x))
      (macro-import (car x) (macro-export-kind e) (macro-export-hname e)
                    phase source)))

  (define phase-diags
    (for/list ([x (in-list selected)]
               #:when (and (cadddr x)
                           (not (= phase (macro-export-phase (caddr x))))))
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

  (values imports (append missing-diags phase-diags)))

(define (macro-require-projection-from-form form exports phase origin replace? source)
  (define d (stx->datum form))
  (define specs
    (cond
      [(and (pair? d) (eq? (car d) 'require))
       (map parse-require-spec (cdr d))]
      [else (list (parse-require-spec d))]))
  (unless (= 1 (length specs))
    (error 'macro-require "projection-from-form expects one require spec: ~a" d))
  (define spec (car specs))
  (define-values (imports diags)
    (macro-require-projection spec exports phase source))
  (values (macro-require form (require-spec-paths spec) phase origin replace? imports)
          diags))

;; ---------------------------------------------------------------------------
;; provide projection

;; specs   : (listof provide-spec)
;; phase   : 0 | 1
;; defs    : (listof macro-binding)     ; local definitions
;; imports : (listof macro-binding)     ; imported bindings
;; -> (values (listof macro-export) (listof diagnostic))
(define (macro-provide-projection specs phase defs imports)
  (define local-defs
    (for/list ([b (in-list defs)]
               #:when (= phase (macro-binding-phase b)))
      b))
  (define local-imports
    (for/list ([b (in-list imports)]
               #:when (= phase (macro-binding-phase b)))
      b))
  (define all-bindings (append local-defs local-imports))

  (define (lookup name)
    (for/first ([b (in-list all-bindings)]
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

  (define (materialize spec)
    (cond
      [(provide-name? spec)
       (define space (provide-name-space spec))
       (define name (provide-id-name (provide-name-id spec)))
       (cond
         [(and space (not (eq? space 'macro)))
          ;; not a macro projection
          (values '() '())]
         [else
          (define b (lookup name))
          (cond
            [b (values (list (binding->export b)) '())]
            [(eq? space 'macro)
             (values '() (list (make-diagnostic
                                'provide
                                (format "undefined macro export: ~a" name)
                                (provide-spec->datum spec))))]
            [else (values '() '())])])]

      [(provide-all-defined? spec)
       (values (map binding->export local-defs) '())]

      [(provide-all-from? spec)
       (define wanted (provide-all-from-paths spec))
       (define (wanted-source? p)
         (or (null? wanted) (ormap (lambda (x) (equal? x p)) wanted)))
       (values
        (for/list ([b (in-list local-imports)]
                   #:when (wanted-source? (macro-binding-source-path b)))
          (binding->export b))
        '())]

      [(provide-rename? spec)
       (for/fold ([exports '()] [diags '()])
                 ([pr (in-list (provide-rename-pairs spec))])
         (define-values (es ds) (materialize (car pr)))
         (define new-name (provide-id-name (cadr pr)))
         (values (append exports
                         (for/list ([e (in-list es)])
                           (struct-copy macro-export e [name new-name])))
                 (append diags ds)))]

      [(provide-prefix? spec)
       (for/fold ([exports '()] [diags '()])
                 ([sub (in-list (provide-prefix-specs spec))])
         (define-values (es ds) (materialize sub))
         (values (append exports
                         (for/list ([e (in-list es)])
                           (struct-copy macro-export e
                                        [name (string->symbol
                                               (format "~a~a"
                                                       (provide-prefix-prefix spec)
                                                       (macro-export-name e)))])))
                 (append diags ds)))]

      [(provide-except? spec)
       (define-values (es ds) (materialize (provide-except-inner spec)))
       (define drop
         (for/list ([n (in-list (provide-except-names spec))])
           (name-spec-name n)))
       (values (for/list ([e (in-list es)]
                          #:unless (memq (macro-export-name e) drop))
                 e)
               ds)]

      [else (values '() (list (make-diagnostic 'provide "bad provide spec" spec)))]))

  (for/fold ([exports '()] [diags '()]) ([spec (in-list specs)])
    (define-values (es ds) (materialize spec))
    (values (append exports es) (append diags ds))))

(define (macro-provide-projection-from-form form phase origin replace? defs imports)
  (define specs (parse-provide-form form))
  (define-values (exports diags)
    (macro-provide-projection specs phase defs imports))
  (values (macro-provide form phase origin replace? exports) diags))

;; ---------------------------------------------------------------------------

(define (assemble-macro-interface path lang exports imports)
  (macro-interface path lang exports imports))
