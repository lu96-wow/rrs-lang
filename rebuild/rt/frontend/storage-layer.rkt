#lang racket/base

;; Layer 2 storage translator.

(provide register-storage-facets!
         storage-module!)

(require racket/list
         (prefix-in ci: "../../core/info/api.rkt")
         (prefix-in cst: "../../core/storage.rkt")
         (prefix-in old: "../../compat/frontend/datum.rkt")
         (prefix-in legacy-storage: "../../compat/frontend/storage.rkt")
         "../../driver/session.rkt"
         "bridge-data.rkt"
         "views.rkt")

(define (register-storage-facets! session)
  (define store (session-store session))
  (for ([schema
         (list
          (ci:make-facet-schema 'function/storage 'function 'one
                                'storage-plan
                                #:producer 'rt-storage
                                #:views '(sexp summary))
          (ci:make-facet-schema 'function/address-taken 'function 'one
                                '(listof local-id)
                                #:producer 'rt-storage
                                #:views '(sexp summary)))])
    (ci:register-schema! store schema))
  (register-storage-views! session)
  (void))

(define (put-facet! session entity facet value)
  (ci:store-put! (session-store session)
                 (ci:info-key entity facet)
                 value
                 #:producer 'rt-storage))

(define (find-fun-decl-by-label decls label)
  (findf (lambda (fd) (equal? (old:fun-decl-label fd) label))
         (old:rt-declarations-funs decls)))

(define (find-typed-fun-by-label mod label)
  (findf (lambda (tf) (equal? (old:typed-fun-label tf) label))
         (old:rt-module-funs mod)))

(define (storage-module! session module-id legacy-optimized-module legacy-decls)
  (define-values (plan-module diags)
    (legacy-storage:plan-rt-module legacy-optimized-module))
  (if (pair? diags)
      (values #f diags)
      (begin
        (for ([entry (in-list (old:storage-plan-module-entries plan-module))])
          (define label (car entry))
          (define legacy-plan (cadr entry))
          (define fd (find-fun-decl-by-label legacy-decls label))
          (unless fd
            (error 'storage-module! "missing function declaration for ~s" label))
          (define sid (legacy-key->symbol-id (old:fun-decl-key fd) 'value))
          (define fid (ci:make-function-id module-id sid))
          (define core-plan (legacy-storage-plan->core legacy-plan fid))
          (put-facet! session fid 'function/storage core-plan)
          (define ltf (find-typed-fun-by-label legacy-optimized-module label))
          (define taken
            (if ltf
                (legacy-address-taken-keys->local-ids
                 (legacy-storage:address-taken-keys ltf)
                 fid)
                '()))
          (put-facet! session fid 'function/address-taken taken))
        (values plan-module '()))))
