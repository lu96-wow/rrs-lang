#lang racket/base

;; Layer 2 declare translator.

(provide register-declare-facets!
         declare-module!)

(require racket/list
         (prefix-in ci: "../../core/info/api.rkt")
         (prefix-in cm: "../../core/module.rkt")
         (prefix-in cdecl: "../../core/declaration.rkt")
         (prefix-in ct: "../../core/types.rkt")
         (prefix-in c: "../../compat/compiler/common/api.rkt")
         (prefix-in old: "../../compat/frontend/datum.rkt")
         (prefix-in legacy-declare: "../../compat/frontend/declare.rkt")
         "../../driver/session.rkt"
         "bridge-data.rkt"
         "views.rkt")

(define (register-declare-facets! session)
  (define store (session-store session))
  (for ([schema
         (list
          (ci:make-facet-schema 'module/declarations 'module 'one
                                'declaration-index
                                #:producer 'rt-declare
                                #:views '(sexp summary))
          (ci:make-facet-schema 'symbol/declaration 'symbol 'one
                                'symbol-declaration
                                #:producer 'rt-declare
                                #:views '(sexp summary))
          (ci:make-facet-schema 'type/definition 'type 'one
                                'type-definition
                                #:producer 'rt-declare
                                #:views '(sexp summary))
          (ci:make-facet-schema 'struct/layout 'type 'one
                                'struct-decl
                                #:producer 'rt-declare
                                #:views '(sexp summary))
          (ci:make-facet-schema 'module/exports 'module 'collection
                                '(listof export-decl)
                                #:producer 'rt-declare
                                #:views '(sexp summary))
          (ci:make-facet-schema 'module/imports 'module 'collection
                                '(listof import-decl)
                                #:producer 'rt-declare
                                #:views '(sexp summary))
          (ci:make-facet-schema 'module/entry 'module 'one
                                'module-entry
                                #:producer 'rt-declare
                                #:views '(sexp summary))
          (ci:make-facet-schema 'binding/language 'module 'one
                                'language-binding-index
                                #:producer 'rt-declare
                                #:views '(sexp summary)))])
    (ci:register-schema! store schema))
  (register-declare-views! session)
  (void))

(define (put-facet! session entity facet value)
  (ci:store-put! (session-store session)
                 (ci:info-key entity facet)
                 value
                 #:producer 'rt-declare))

(define (declare-module! session module-id legacy-mm legacy-imports
                         legacy-scope-world entry-module-id)
  (define-values (decls diags)
    (legacy-declare:declare-rt-module
     legacy-mm
     #:imports legacy-imports
     #:scope-world legacy-scope-world))
  (if (pair? diags)
      (values #f diags)
      (let* ([entry-mod
              (and entry-module-id
                   (ci:module-id? entry-module-id)
                   (ci:module-id=? module-id entry-module-id)
                   (c:entry-module (ci:module-id-path entry-module-id)))]
             [entry-fn (legacy-declare:module-entry-function decls entry-mod)]
             [entry-fid
              (and entry-fn
                   (legacy-key->function-id
                    module-id
                    (old:entry-function-key entry-fn)))]
             [bundle
              (legacy-declarations->core-bundle
               module-id decls #:entry-function-id entry-fid)])
        ;; declarations index
        (put-facet! session module-id 'module/declarations
                    (declarations-bundle-index bundle))
        ;; one facet per symbol declaration
        (for ([sd (in-list (declarations-bundle-symbols bundle))])
          (put-facet! session (cdecl:symbol-declaration-id sd)
                      'symbol/declaration sd))
        ;; nominal type definitions
        (for ([td (in-list (declarations-bundle-type-definitions bundle))])
          (put-facet! session (ct:type-definition-id td)
                      'type/definition td))
        ;; struct layouts
        (for ([sd (in-list (declarations-bundle-struct-decls bundle))])
          (put-facet! session (ct:struct-decl-type-id sd)
                      'struct/layout sd))
        (put-facet! session module-id 'module/exports
                    (declarations-bundle-exports bundle))
        (put-facet! session module-id 'module/imports
                    (declarations-bundle-imports bundle))
        (put-facet! session module-id 'module/entry
                    (cm:make-module-entry module-id entry-fid))
        (put-facet! session module-id 'binding/language
                    (declarations-bundle-language-index bundle))
        (values decls '()))))
