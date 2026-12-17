#lang racket/base

;; Scheme runtime value require projection from the shared module protocol.
;;
;; The macro frontend owns macro/phase projection.  The scheme language core
;; projects the same require forms onto value declarations exported by provider
;; scheme modules: functions and module globals.  Cross-world requires
;; (scheme -> rt) are boundary dependencies handled by the unified frontend
;; graph; they have no scheme declarations here and are ignored by this
;; projection.

(provide project-scheme-imports
         scheme-import-provider-value)

(require racket/list
         "../../common/api.rkt"
         "../../common/module-spec.rkt"
         "../../common/diagnostic.rkt"
         "../../common/error.rkt"
         "../../macro/model.rkt"
         "datum.rkt"
         "forms.rkt")

;; ---------------------------------------------------------------------------
;; require forms in language-facing syntax

(define (collect-runtime-require-forms forms)
  (define out-rev '())
  (for ([entry (in-list forms)])
    (define f (car entry))
    (define replace? (cadr entry))
    (define es (and (stx? f) (syntax-list-elements f)))
    (when (and es (identifier? (car es)) (eq? (stx-e (car es)) 'require))
      (for ([spec-syn (in-list (cdr es))])
        (define spec (parse-require-spec (stx->datum spec-syn)))
        (for ([item (in-list (require-spec-items spec phase-runtime))])
          (when (phase=? (car item) phase-runtime)
            (set! out-rev
                  (cons (cons (cdr item) replace?) out-rev)))))))
  (reverse out-rev))

;; ---------------------------------------------------------------------------
;; provider declaration lookup

;; Find a value declaration by key in local funs/globals or -- for re-export
;; providers -- in the provider's own imports.  Returns (list kind label) or
;; #f.
(define (scheme-import-provider-value provider key)
  (define fd
    (findf (lambda (d) (equal? key (scheme-fun-decl-key d)))
           (scheme-declarations-funs provider)))
  (cond
    [fd (list 'fun (scheme-fun-decl-label fd))]
    [else
     (define gd
       (findf (lambda (d) (equal? key (scheme-global-decl-key d)))
              (scheme-declarations-globals provider)))
     (cond
       [gd (list 'global (scheme-global-decl-label gd))]
       [else
        (define imp
          (findf (lambda (i)
                   (and (eq? (scheme-import-decl-space i) 'value)
                        (equal? key (scheme-import-decl-key i))))
                 (scheme-declarations-imports provider)))
        (and imp
             (list (scheme-import-decl-kind imp)
                   (scheme-import-decl-label imp)))] )]))

(define (declaration-export-entries decls)
  (for/list ([e (in-list (scheme-declarations-exports decls))]
             #:when (eq? (scheme-export-decl-space e) 'value))
    (list (scheme-export-decl-name e) 'value e)))

;; ---------------------------------------------------------------------------
;; projection

;; project-scheme-imports :
;;   macro-module x provider-decls-hash[path -> scheme-declarations]
;;   -> (values scheme-imports diagnostics)
(define (project-scheme-imports macro-module provider-decls)
  (define diags-rev '())
  (define binding-order-rev '())
  (define binding-table (make-hash)) ; (space . local) -> import decl

  (define (add-diag! who msg form)
    (set! diags-rev (cons (make-diagnostic who msg form) diags-rev)))

  (define (record-binding! local space key kind label replace?
                           source-path export-name)
    (define k (cons space local))
    (define old (hash-ref binding-table k #f))
    (define entry
      (make-scheme-import-decl local space key kind label
                               source-path export-name))
    (cond
      [(not old)
       (hash-set! binding-table k entry)
       (set! binding-order-rev (cons k binding-order-rev))]
      [(equal? (scheme-import-decl-key old) key)
       ;; Same identity re-import is idempotent.
       (void)]
      [replace?
       (hash-set! binding-table k entry)]
      [else
       (add-diag! 'scheme-require
                  (format "conflicting value imports for ~a" local)
                  (list 'import local space key))]))

  (define (import-export! provider local space export replace?)
    (define key (scheme-export-decl-key export))
    (define source-path (scheme-declarations-path provider))
    (define export-name (scheme-export-decl-name export))
    (define found (scheme-import-provider-value provider key))
    (cond
      [found
       (define kind (car found))
       (define label (cadr found))
       (record-binding! local space key kind label replace?
                        source-path export-name)]
      [else
       (add-diag! 'scheme-require
                  (format "provider ~a has no declaration for export ~a"
                          source-path local)
                  (list 'export local space key))]))

  (define (project-spec! spec replace? provider)
    (define entries (declaration-export-entries provider))
    (define-values (selected missing) (resolve-require-spec spec entries))
    (for ([n (in-list missing)]
          #:when (eq? (name-spec-space n) 'value))
      (add-diag! 'scheme-require
                 (format "no such value export: ~a" (name-spec-name n))
                 (name-spec->datum n)))
    (for ([x (in-list selected)])
      (define local (car x))
      (define space (cadr x))
      (define export (caddr x))
      (when (eq? space 'value)
        (import-export! provider local space export replace?))))

  (define require-forms
    (collect-runtime-require-forms
     (effective-scheme-forms (macro-module-syntax macro-module))))

  (for ([item (in-list require-forms)])
    (define spec (car item))
    (define replace? (cdr item))
    (for ([path (in-list (require-spec-paths spec))])
      (define provider (hash-ref provider-decls path #f))
      ;; Macro-only modules, default syntax layers, and rt boundary modules
      ;; carry no scheme runtime declarations here.
      (when provider
        (project-spec! spec replace? provider))))

  (define bindings
    (for/list ([k (in-list (reverse binding-order-rev))])
      (hash-ref binding-table k)))
  (values (make-scheme-imports bindings)
          (reverse diags-rev)))
