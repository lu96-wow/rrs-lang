#lang racket/base

;; Exact macro projections over rebuilt require/provide spec structs.

(provide macro-require-projection
         macro-provide-projection
         assemble-macro-interface)

(require racket/list
         "../common/api.rkt"
         "../common/diagnostics.rkt"
         "model.rkt")

(define (as-list x) (if (vector? x) (vector->list x) x))

;; ---------------------------------------------------------------------------
;; require projection

;; Entries: (list name space export) where space is always 'macro here.
(define (find-entry entries name space)
  (for/list ([e (in-list entries)]
             #:when (and (eq? (car e) name)
                         (or (not space) (eq? space 'macro))))
    e))

(define (resolve-require-spec spec entries)
  ;; Entries are (list local-name space export ...).  Nested specs compose:
  ;; the inner spec first projects entries, then the outer prefix/only/except/
  ;; rename transform is applied to the resulting local names.
  (define (find-in es name space)
    (for/list ([e (in-list es)]
               #:when (and (eq? (car e) name)
                           (or (not space) (eq? space (cadr e)))))
      e))
  (define (missing-for n hits)
    (if (and (name-spec-space n) (null? hits))
        (list n)
        '()))
  (cond
    [(req-path? spec)
     (values (for/list ([e (in-list entries)])
               (list (car e) (cadr e) (caddr e) #f))
             '())]
    [(req-combine? spec)
     (define-values (selected missing)
       (for/fold ([srev '()] [mrev '()])
                 ([inner (in-list (req-combine-specs spec))])
         (define-values (s m) (resolve-require-spec inner entries))
         (values (append (reverse s) srev) (append (reverse m) mrev))))
     (values (reverse selected) (reverse missing))]
    [(req-rename? spec)
     (define-values (inner missing-inner)
       (resolve-require-spec (req-rename-inner spec) entries))
     (define-values (selected-rev missing-rev)
       (for/fold ([selected-rev '()] [missing-rev missing-inner])
                 ([pr (in-list (req-rename-pairs spec))])
         (define old (car pr))
         (define new (cadr pr))
         (define hits (find-in inner (name-spec-name old)
                               (name-spec-space old)))
         (values
          (for/fold ([acc selected-rev]) ([e (in-list hits)])
            (cons (list new (cadr e) (caddr e) #t) acc))
          (append (missing-for old hits) missing-rev))))
     (values (reverse selected-rev) (reverse missing-rev))]
    [(req-prefix? spec)
     (define-values (selected missing)
       (resolve-require-spec (req-prefix-inner spec) entries))
     (values
      (for/list ([x (in-list selected)])
        (list (string->symbol (format "~a~a" (req-prefix-prefix spec) (car x)))
              (cadr x) (caddr x) (cadddr x)))
      missing)]
    [(req-only? spec)
     (define-values (inner missing-inner)
       (resolve-require-spec (req-only-inner spec) entries))
     (define-values (selected-rev missing-rev)
       (for/fold ([selected-rev '()] [missing-rev missing-inner])
                 ([n (in-list (req-only-names spec))])
         (define hits (find-in inner (name-spec-name n) (name-spec-space n)))
         (values
          (for/fold ([acc selected-rev]) ([e (in-list hits)])
            (cons (list (car e) (cadr e) (caddr e) #t) acc))
          (append (missing-for n hits) missing-rev))))
     (values (reverse selected-rev) (reverse missing-rev))]
    [(req-except? spec)
     (define-values (inner missing-inner)
       (resolve-require-spec (req-except-inner spec) entries))
     (define-values (selected missing-rev)
       (for/fold ([es inner] [mrev missing-inner])
                 ([n (in-list (req-except-names spec))])
         (define hits (find-in es (name-spec-name n) (name-spec-space n)))
         (define drop-name (name-spec-name n))
         (define drop-space (name-spec-space n))
         (values
          (for/list ([e (in-list es)]
                     #:unless (and (eq? (car e) drop-name)
                                   (or (not drop-space)
                                       (eq? (cadr e) drop-space))))
            e)
          (append (missing-for n hits) mrev))))
     (values selected (reverse missing-rev))]
    [(req-for-phase? spec)
     (define-values (selected-rev missing-rev)
       (for/fold ([selected-rev '()] [missing-rev '()])
                 ([inner (in-list (req-for-phase-specs spec))])
         (define-values (s m) (resolve-require-spec inner entries))
         (values (append (reverse s) selected-rev)
                 (append (reverse m) missing-rev))))
     (values (reverse selected-rev) (reverse missing-rev))]
    [else (values '() '())]))

(define (phase-shift-rank p)
  (case p
    [(runtime) 0]
    [(syntax) 1]
    [(meta-syntax) 2]
    [else #f]))

;; require item phase -> allowed export binding phases -> result binding phase.
;; Runtime exports can shift up to syntax/meta-syntax; downward shifts are
;; rejected with a diagnostic.
(define (phase-shift-allowed? require-phase export-phase)
  (define rq (phase-shift-rank require-phase))
  (define ex (phase-shift-rank export-phase))
  (and rq ex (<= ex rq)))

(define (macro-require-projection spec exports phase source)
  (define exports* (as-list exports))
  (cond
    [(req-for-phase? spec)
     (define target (req-for-phase-phase spec))
     (for/fold ([imports '()] [diags '()])
               ([inner (in-list (req-for-phase-specs spec))])
       (define paths (require-spec-paths inner))
       (if (or (null? paths)
               (for/or ([p (in-list paths)]) (module-path=? p source)))
           (let-values ([(is ds)
                         (macro-require-projection inner exports target source)])
             (values (append imports is) (append diags ds)))
           (values imports diags)))]
    [else
     (define entries
       (for/list ([e (in-list exports*)])
         (list (macro-export-name e) 'macro e)))
     (define-values (selected missing)
       (resolve-require-spec spec entries))
     (define imports
       (for/list ([x (in-list selected)]
                  #:when (phase-shift-allowed? phase
                                               (macro-export-phase (caddr x))))
         (define e (caddr x))
         (make-macro-import (car x) (macro-export-kind e) (macro-export-hname e)
                            phase source)))
     (define phase-diags
       (for/list ([x (in-list selected)]
                  #:when (and (cadddr x)
                              (not (phase-shift-allowed?
                                    phase (macro-export-phase (caddr x))))))
         (define e (caddr x))
         (make-diagnostic
          'require 'require
          (format "phase mismatch for macro ~a: cannot import phase ~a binding into phase ~a"
                  (car x) (macro-export-phase e) phase)
          #:form (macro-export->datum e))))
     (define missing-diags
       (for/list ([n (in-list missing)]
                  #:when (eq? (name-spec-space n) 'macro))
         (make-diagnostic
          'require 'require
          (format "no such macro export: ~a" (name-spec-name n))
          #:form (name-spec->datum n))))
     (values imports (append missing-diags phase-diags))]))

;; ---------------------------------------------------------------------------
;; provide projection

(define (macro-provide-projection specs phase defs imports)
  (define defs* (as-list defs))
  (define imports* (as-list imports))
  (define (bindings-at phase*)
    (append
     (for/list ([b (in-list defs*)]
                #:when (phase=? phase* (macro-binding-phase b))) b)
     (for/list ([b (in-list imports*)]
                #:when (phase=? phase* (macro-binding-phase b))) b)))
  (define (lookup name phase*)
    (for/first ([b (in-list (bindings-at phase*))]
                #:when (eq? (macro-binding-name b) name))
      b))
  (define (binding->export b)
    (make-macro-export (macro-binding-name b)
                       (macro-binding-kind b)
                       (macro-binding-hname b)
                       (macro-binding-phase b)
                       (if (eq? (macro-binding-origin b) 'imported)
                           'imported
                           'defined)))
  (define (rename-export e new-name)
    (make-macro-export new-name (macro-export-kind e) (macro-export-hname e)
                       (macro-export-phase e) (macro-export-origin e)))
  (define (provide-id-name id) (if (stx? id) (stx-e id) id))
  (define (materialize spec phase*)
    (cond
      [(provide-name? spec)
       (define space (provide-name-space spec))
       (define name (provide-id-name (provide-name-id spec)))
       (cond
         [(and space (not (eq? space 'macro)))
          (values '() '())]
         [else
          (define b (lookup name phase*))
          (cond
            [b (values (list (binding->export b)) '())]
            [(eq? space 'macro)
             (values '()
                     (list (make-diagnostic
                            'provide 'provide
                            (format "undefined macro export: ~a" name)
                            #:form (provide-spec->datum spec))))]
            [else (values '() '())])])]
      [(provide-all-defined? spec)
       (values
        (for/list ([b (in-list defs*)]
                   #:when (phase=? phase* (macro-binding-phase b)))
          (binding->export b))
        '())]
      [(provide-struct-out? spec) (values '() '())]
      [(provide-all-from? spec)
       (define wanted (provide-all-from-paths spec))
       (define (wanted-source? p)
         (or (null? wanted)
             (for/or ([x (in-list wanted)]) (module-path=? x p))))
       (values
        (for/list ([b (in-list imports*)]
                   #:when (and (phase=? phase* (macro-binding-phase b))
                               (wanted-source? (macro-binding-source-path b))))
          (binding->export b))
        '())]
      [(provide-rename? spec)
       (for/fold ([exports '()] [diags '()])
                 ([pr (in-list (provide-rename-pairs spec))])
         (define-values (es ds) (materialize (car pr) phase*))
         (define new-name (provide-id-name (cadr pr)))
         (values (append exports (for/list ([e (in-list es)])
                                   (rename-export e new-name)))
                 (append diags ds)))]
      [(provide-prefix? spec)
       (for/fold ([exports '()] [diags '()])
                 ([sub (in-list (provide-prefix-specs spec))])
         (define-values (es ds) (materialize sub phase*))
         (values
          (append exports
                  (for/list ([e (in-list es)])
                    (rename-export
                     e
                     (string->symbol
                      (format "~a~a" (provide-prefix-prefix spec)
                              (macro-export-name e))))))
          (append diags ds)))]
      [(provide-except? spec)
       (define-values (es ds) (materialize (provide-except-inner spec) phase*))
       (define drop
         (for/list ([n (in-list (provide-except-names spec))]
                    #:when (let ([sp (name-spec-space n)])
                             (or (not sp) (eq? sp 'macro))))
           (name-spec-name n)))
       (values (for/list ([e (in-list es)]
                          #:unless (memq (macro-export-name e) drop))
                 e)
               ds)]
      [(provide-combine? spec)
       (for/fold ([exports '()] [diags '()])
                 ([sub (in-list (provide-combine-specs spec))])
         (define-values (es ds) (materialize sub phase*))
         (values (append exports es) (append diags ds)))]
      [(provide-for-phase? spec)
       (for/fold ([exports '()] [diags '()])
                 ([sub (in-list (provide-for-phase-specs spec))])
         (define-values (es ds)
           (materialize sub (provide-for-phase-phase spec)))
         (values (append exports es) (append diags ds)))]
      [else (values '()
                    (list (make-diagnostic 'provide 'provide "bad provide spec" #:form spec)))]))
  (for/fold ([exports '()] [diags '()]) ([spec (in-list specs)])
    (define-values (es ds) (materialize spec phase))
    (values (append exports es) (append diags ds))))

(define (assemble-macro-interface path lang exports imports)
  (make-macro-interface path lang exports imports))
