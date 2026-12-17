#lang racket/base

;; Scheme value provide projection over the shared module protocol.
;;
;; Local definitions (functions/globals) and imported value bindings can be
;; exported with the standard provide operators: bare/`(value x)` names,
;; rename-out, prefix-out, except-out, all-defined-out, all-from-out, and
;; runtime-phase for-phase.  Duplicate export names with different keys are
;; errors unless the provide form is wrapped in `replace`.

(provide project-scheme-provides)

(require racket/list
         "../../common/api.rkt"
         "../../common/module-spec.rkt"
         "../../common/diagnostic.rkt"
         "../../common/error.rkt"
         "../../macro/model.rkt"
         "datum.rkt"
         "forms.rkt")

(define (collect-provide-forms forms)
  (for/list ([entry (in-list forms)]
             #:when (let ([es (and (stx? (car entry))
                                   (syntax-list-elements (car entry)))])
                      (and es (identifier? (car es))
                           (eq? (stx-e (car es)) 'provide))))
    entry))

;; project-scheme-provides :
;;   macro-module x local-defs x imports
;;   -> (values (listof scheme-export-decl) diagnostics)
;;
;; local-defs : ((name space key) ...) in source definition order.
;; imports    : (listof scheme-import-decl)
(define (project-scheme-provides macro-module local-defs imports)
  (define forms (collect-provide-forms
                 (effective-scheme-forms (macro-module-syntax macro-module))))
  (define diags-rev '())

  (define (add-diag! msg form)
    (set! diags-rev
          (cons (make-diagnostic 'scheme-provide msg form) diags-rev)))

  (define (all-defined-exports)
    (for/list ([d (in-list local-defs)])
      (make-scheme-export-decl (car d) (cadr d) (caddr d))))

  (if (null? forms)
      (values (all-defined-exports) '())
      (let ()
        (define export-order-rev '())
        (define export-table (make-hash)) ; (space . name) -> export decl

        (define (local-by-name space name)
          (findf (lambda (d)
                   (and (eq? (cadr d) space) (eq? (car d) name)))
                 local-defs))
        (define (import-by-name space name)
          (findf (lambda (i)
                   (and (eq? (scheme-import-decl-space i) space)
                        (eq? (scheme-import-decl-local i) name)))
                 imports))
        (define (lookup-value name)
          (or (local-by-name 'value name)
              (and (import-by-name 'value name) #t)))
        (define (lookup-value-key name)
          (define d (local-by-name 'value name))
          (cond
            [d (values 'local (caddr d))]
            [else
             (define i (import-by-name 'value name))
             (and i
                  (values 'import (scheme-import-decl-key i)))]))
        (define (local-bare name)
          (filter (lambda (d) (and (eq? (cadr d) 'value)
                                   (eq? (car d) name)))
                  local-defs))
        (define (import-bare name)
          (filter (lambda (i)
                    (and (eq? (scheme-import-decl-space i) 'value)
                         (eq? (scheme-import-decl-local i) name)))
                  imports))
        (define (resolve-name name space src)
          (cond
            [(and space (not (eq? space 'value)))
             ;; Other spaces are owned by other consumers (macro/type/label).
             '()]
            [space
             (define-values (how key) (lookup-value-key name))
             (if key
                 (list (make-scheme-export-decl name 'value key))
                 (begin
                   (add-diag! (format "undefined value export: ~a" name) src)
                   '()))]
            [else
             (define locals (local-bare name))
             (define imps (import-bare name))
             (cond
               [(or (pair? locals) (pair? imps))
                (append
                 (for/list ([d (in-list locals)])
                   (make-scheme-export-decl name 'value (caddr d)))
                 (for/list ([i (in-list imps)])
                   (make-scheme-export-decl
                    name 'value (scheme-import-decl-key i))))]
               [else
                (add-diag! (format "undefined export: ~a" name) src)
                '()])]))

        (define (id->name id)
          (cond
            [(stx? id) (stx->datum id)]
            [(identifier? id) (stx-e id)]
            [else id]))

        (define (materialize spec phase)
          (cond
            [(not (phase=? phase phase-runtime)) '()]
            [(provide-name? spec)
             (define id (provide-name-id spec))
             (resolve-name (id->name id) (provide-name-space spec) spec)]
            [(provide-all-defined? spec)
             (all-defined-exports)]
            [(provide-all-from? spec)
             (define wanted (provide-all-from-paths spec))
             (define (wanted-source? p)
               (or (null? wanted)
                   (ormap (lambda (x) (equal? x p)) wanted)))
             (for/list ([i (in-list imports)]
                        #:when (and (eq? (scheme-import-decl-space i) 'value)
                                    (wanted-source?
                                     (scheme-import-decl-source-path i))))
               (make-scheme-export-decl
                (scheme-import-decl-local i)
                'value
                (scheme-import-decl-key i)))]
            [(provide-rename? spec)
             (append*
              (for/list ([pr (in-list (provide-rename-pairs spec))])
                (define new-name (id->name (cadr pr)))
                (for/list ([e (in-list (materialize (car pr) phase))])
                  (make-scheme-export-decl
                   new-name
                   (scheme-export-decl-space e)
                   (scheme-export-decl-key e)))))]
            [(provide-prefix? spec)
             (define prefix (symbol->string (provide-prefix-prefix spec)))
             (append*
              (for/list ([sub (in-list (provide-prefix-specs spec))])
                (for/list ([e (in-list (materialize sub phase))])
                  (make-scheme-export-decl
                   (string->symbol
                    (string-append prefix
                                   (symbol->string
                                    (scheme-export-decl-name e))))
                   (scheme-export-decl-space e)
                   (scheme-export-decl-key e)))))]
            [(provide-except? spec)
             (define es (materialize (provide-except-inner spec) phase))
             (define drop (provide-except-names spec))
             (for/list ([e (in-list es)]
                        #:unless (for/or ([n (in-list drop)])
                                   (and (eq? (name-spec-name n)
                                             (scheme-export-decl-name e))
                                        (or (not (name-spec-space n))
                                            (eq? (name-spec-space n)
                                                 (scheme-export-decl-space e))))))
               e)]
            [(provide-for-phase? spec)
             (if (phase=? (provide-for-phase-phase spec) phase-runtime)
                 (append*
                  (for/list ([sub (in-list (provide-for-phase-specs spec))])
                    (materialize sub phase-runtime)))
                 '())]
            [else '()]))

        (for ([form-entry (in-list forms)])
          (define form (car form-entry))
          (define replace? (cadr form-entry))
          (define specs (parse-provide-form form))
          (define new-exports (append* (map (lambda (s) (materialize s phase-runtime))
                                            specs)))
          (when replace?
            (define drop-keys
              (map (lambda (e)
                     (cons (scheme-export-decl-space e)
                           (scheme-export-decl-name e)))
                   new-exports))
            (for ([k (in-list drop-keys)])
              (when (hash-has-key? export-table k)
                (hash-remove! export-table k)))
            (set! export-order-rev
                  (filter (lambda (k) (not (member k drop-keys)))
                          export-order-rev)))
          (for ([e (in-list new-exports)])
            (define k (cons (scheme-export-decl-space e)
                            (scheme-export-decl-name e)))
            (define old (hash-ref export-table k #f))
            (cond
              [(not old)
               (hash-set! export-table k e)
               (set! export-order-rev (cons k export-order-rev))]
              [(equal? (scheme-export-decl-key old) (scheme-export-decl-key e))
               (void)]
              [else
               (add-diag!
                (format "conflicting exports for ~a"
                        (scheme-export-decl-name e))
                (list 'export (scheme-export-decl-name e)
                      (scheme-export-decl-key old)
                      (scheme-export-decl-key e)))])))

        (define exports
          (for/list ([k (in-list (reverse export-order-rev))]
                     #:when (hash-has-key? export-table k))
            (hash-ref export-table k)))
        (values exports (reverse diags-rev)))))
