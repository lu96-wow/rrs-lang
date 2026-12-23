#lang racket/base

;; require/provide processing for module expansion.

(provide normalize-protocol-form
         install-macro!
         handle-require-form!
         record-export-request!)

(require racket/list
         "../common/api.rkt"
         "../common/error.rkt"
         "module-state.rkt"
         "context.rkt"
         "model.rkt"
         "module-env.rkt"
         "phase-store.rkt"
         "phase-env.rkt"
         "interface.rkt")

(define (normalize-protocol-form form source-dir)
  (define-values (form* _deps) (resolve-protocol-form form source-dir))
  form*)

(define (install-macro! st local-name hname transformer replace?
                        [phase phase-runtime])
  (add-binding! (expansion-state-world st)
                (expansion-state-module-scopes st)
                'macro local-name
                (make-binding 'transformer (cons hname transformer) hname)
                phase replace?)
  (state-set-phase-store!
   st (phase-store-set (expansion-state-phase-store st) hname transformer)))

;; require-handler : (require-form, replace?, phase-store, defs
;;                   -> (values macro-require-result phase-store))
(define (handle-require-form! st req-form replace? require-handler)
  (unless require-handler
    (raise-syntax-error 'require "no require handler in this expansion" req-form))
  (define req-form*
    (normalize-protocol-form req-form (expansion-state-source-dir st)))
  (define old-defs (reverse (expansion-state-bindings-rev st)))
  (define-values (result store*)
    (require-handler req-form* replace?
                     (expansion-state-phase-store st) old-defs))
  (state-set-phase-store! st store*)
  (unless (macro-require-result? result)
    (raise-syntax-error 'require
                        "require handler must return a macro-require-result"
                        req-form))

  (define effective-defs (macro-require-result-effective-defs result))
  (define effective-keys
    (for/list ([e (in-list effective-defs)]) (macro-binding-key e)))
  (define removed
    (for/list ([e (in-list old-defs)]
               #:unless (member (macro-binding-key e) effective-keys))
      e))
  (state-set-bindings! st (reverse effective-defs))
  (when (pair? removed)
    (define removed-keys (map macro-binding-key removed))
    (state-set-definitions!
     st
     (filter (lambda (d) (not (member (macro-def-key d) removed-keys)))
             (expansion-state-definitions-rev st)))
    (for ([e (in-list removed)])
      (remove-prepared-name-kind-phase! st
                                        (macro-binding-kind e)
                                        (macro-binding-phase e)
                                        (macro-binding-name e)
                                        (macro-binding-scope-ids e))))

  (define new-imports
    (reverse
     (for/fold ([acc-rev '()])
               ([be (in-list (macro-require-result-bindings result))])
       (if (for/or ([old (in-list acc-rev)]) (same-identity? old be))
           acc-rev
           (cons be acc-rev)))))
  (define old-imports (reverse (expansion-state-import-bindings-rev st)))

  (define (old-import-for be)
    (findf (lambda (old) (same-name/phase? old be)) old-imports))

  ;; Re-requiring the same binding is idempotent.  A different identity with
  ;; the same name/phase is installed; add-binding! then either rejects it or,
  ;; under replace, supersedes the old scope binding.
  (define pending-imports
    (for/list ([be (in-list new-imports)]
               #:unless (let ([old (old-import-for be)])
                          (and old (same-identity? old be))))
      be))

  ;; Install imported macro-language bindings.  Transformers go into the
  ;; macro space at runtime phase; phase values go into the value space at
  ;; the syntax phase and into this module's phase frame.
  (for ([be (in-list pending-imports)])
    (define hn (macro-binding-hname be))
    (define name (macro-binding-name be))
    (case (macro-binding-kind be)
      [(transformer)
       (define transformer
         (phase-store-ref (expansion-state-phase-store st) hn))
       (unless transformer
         (raise-syntax-error 'require
                             (format "macro ~a from ~a has no implementation"
                                     name (macro-binding-source-path be))
                             req-form))
       (install-macro! st name hn transformer replace?
                       (macro-binding-phase be))]
      [(phase-value)
       (unless (phase-store-has? (expansion-state-phase-store st) hn)
         (raise-syntax-error 'require
                             (format "phase value ~a from ~a has no implementation"
                                     name (macro-binding-source-path be))
                             req-form))
       (add-binding! (expansion-state-world st)
                     (expansion-state-module-scopes st)
                     'value name
                     (make-binding 'variable (hname-id hn) hn)
                     (macro-binding-phase be) replace?)
       (eval-frame-define-box! (ectx-phase-env (expansion-state-mectx st))
                               (hname-id hn)
                               (phase-store-ref (expansion-state-phase-store st) hn))]
      [else (error 'module-expand "unknown macro binding kind: ~a"
                   (macro-binding-kind be))]))

  ;; Keep the printable import list in sync with the scope table.  A replacing
  ;; require drops the old binding for a name it actually replaces; identical
  ;; re-imports keep the existing record.
  (define superseded
    (if replace?
        (for/list ([old (in-list old-imports)]
                   #:when (for/or ([new (in-list new-imports)])
                            (and (same-name/phase? old new)
                                 (not (hname=? (macro-binding-hname old)
                                               (macro-binding-hname new))))))
          old)
        '()))
  (state-set-import-bindings!
   st
   (reverse (append pending-imports
                    (filter (lambda (old)
                              (not (memq old superseded)))
                            old-imports))))

  (define requests (macro-require-result-requests result))
  (define request-imports (macro-require-result-request-imports result))
  (set-expansion-state-require-resolutions-rev!
   st
   (append (reverse (map cons requests request-imports))
           (expansion-state-require-resolutions-rev st)))
  req-form*)

(define (record-export-request! st form replace? provide-handler)
  (define form*
    (normalize-protocol-form form (expansion-state-source-dir st)))
  (when provide-handler (provide-handler form*))
  (state-add-provide-request!
   st
   (parse-macro-provide-form form* phase-runtime (syntax-origin form*)
                             replace?
                             ((expansion-state-current-form-index st))))
  form*)
