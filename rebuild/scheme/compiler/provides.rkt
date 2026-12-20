#lang racket/base

;; Scheme value/type provide projection over the shared module protocol.
;;
;; Local definitions (functions/globals/records) and imported value/type
;; bindings can be exported with the standard provide operators: bare or
;; `(value x)`/`(type x)` names, struct-out, rename-out, prefix-out,
;; except-out, all-defined-out, all-from-out, and runtime-phase for-phase.
;; Duplicate export names with different keys are errors unless the provide
;; form is wrapped in `replace`.

(provide project-scheme-provides)

(require racket/list
         "../../rt/compiler/common/api.rkt"
         "../../rt/compiler/common/module-spec.rkt"
         "../../rt/compiler/common/diagnostic.rkt"
         "../../rt/compiler/common/error.rkt"
         "../../rt/compiler/macro/model.rkt"
         "datum.rkt"
         "forms.rkt"
         "names.rkt")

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
        (define (supported-space? sp) (memq sp '(value type)))
        (define (lookup-key space name)
          (define d (local-by-name space name))
          (cond
            [d (values 'local (caddr d))]
            [else
             (define i (import-by-name space name))
             (and i
                  (values 'import (scheme-import-decl-key i)))]))
        ;; Bare names may also be macros owned by the macro frontend.  A
        ;; module that exports both runtime values and macros must let the
        ;; macro projection handle its macro names without a false
        ;; "undefined export" diagnostic here.
        (define (macro-exported? name)
          (define exports
            (macro-interface-exports (macro-module-interface macro-module)))
          (and (ormap (lambda (e)
                        (and (eq? (macro-export-name e) name)
                             (eq? (macro-export-phase e) phase-runtime)))
                      exports)
               #t))
        (define (local-bare name)
          (filter (lambda (d)
                    (and (supported-space? (cadr d))
                         (eq? (car d) name)))
                  local-defs))
        (define (import-bare name)
          (filter (lambda (i)
                    (and (supported-space? (scheme-import-decl-space i))
                         (eq? (scheme-import-decl-local i) name)))
                  imports))
        (define (resolve-name name space src)
          (cond
            [(and space (not (supported-space? space)))
             ;; Other spaces are owned by other consumers (macro/label).
             '()]
            [space
             (define-values (how key) (lookup-key space name))
             (if key
                 (list (make-scheme-export-decl name space key))
                 (begin
                   (add-diag! (format "undefined ~a export: ~a" space name)
                              src)
                   '()))]
            [else
             (define locals (local-bare name))
             (define imps (import-bare name))
             (cond
               [(or (pair? locals) (pair? imps))
                (append
                 (for/list ([d (in-list locals)])
                   (make-scheme-export-decl name (cadr d) (caddr d)))
                 (for/list ([i (in-list imps)])
                   (make-scheme-export-decl
                    name (scheme-import-decl-space i)
                    (scheme-import-decl-key i))))]
               [(macro-exported? name) '()]
               [else
                (add-diag! (format "undefined export: ~a" name) src)
                '()])]))

        (define (struct-out-exports name src)
          (define local (local-by-name 'type name))
          (define imp (import-by-name 'type name))
          (define-values (key fields)
            (cond
              [local (values (caddr local) (if (>= (length local) 4)
                                               (cadddr local)
                                               '()))]
              [imp
               (define label (scheme-import-decl-label imp))
               (if (and (list? label)
                        (= 3 (length label))
                        (eq? (car label) 'record-type))
                   (values (scheme-import-decl-key imp) (caddr label))
                   (values #f '()))]
              [else (values #f '())]))
          (if (not key)
              (begin
                (add-diag! (format "undefined struct type: ~a" name) src)
                '())
              (let* ([path (cadr key)]
                     [vk (lambda (n) (scheme-module-key path n))])
                (append
                 (list (make-scheme-export-decl name 'type key))
                 (list (make-scheme-export-decl name 'value (vk name)))
                 (list (make-scheme-export-decl
                        (string->symbol (string-append (symbol->string name) "?"))
                        'value
                        (vk (string->symbol
                             (string-append (symbol->string name) "?")))))
                 (for/list ([f (in-list fields)])
                   (define an
                     (string->symbol
                      (string-append (symbol->string name) "-"
                                     (symbol->string f))))
                   (make-scheme-export-decl an 'value (vk an)))))))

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
            [(provide-struct-out? spec)
             (struct-out-exports (id->name (provide-struct-out-id spec)) spec)]
            [(provide-all-from? spec)
             (define wanted (provide-all-from-paths spec))
             (define (wanted-source? p)
               (or (null? wanted)
                   (ormap (lambda (x) (equal? x p)) wanted)))
             (for/list ([i (in-list imports)]
                        #:when (and (supported-space?
                                     (scheme-import-decl-space i))
                                    (wanted-source?
                                     (scheme-import-decl-source-path i))))
               (make-scheme-export-decl
                (scheme-import-decl-local i)
                (scheme-import-decl-space i)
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
