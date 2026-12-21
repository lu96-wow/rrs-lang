#lang racket/base

;; Layer S2 scheme lower translator: legacy per-module core module -> typed
;; core/ir facets + scheme metadata facets.

(provide register-lower-facets!
         lower-scheme-module!
         commit-scheme-start-function!
         commit-scheme-program-index!
         (struct-out scheme-module-core-result))

(require racket/list
         (prefix-in ci: "../../core/info/api.rkt")
         (prefix-in cm: "../../core/module.rkt")
         (prefix-in cir: "../../core/ir.rkt")
         (prefix-in ocore: "../../compat/rt/compiler/core/api.rkt")
         "../../driver/session.rkt"
         "../records.rkt"
         "bridge-data.rkt"
         "declare-layer.rkt"
         "views.rkt")

(struct scheme-module-core-result
  (module-id
   index
   function-ids
   global-ids
   functions        ; (listof (cons function-id core-function))
   globals)         ; (listof (cons global-id core-global))
  #:transparent)

(define (register-lower-facets! session)
  (define store (session-store session))
  (for ([schema
         (list
          (ci:make-facet-schema 'function/core 'function 'one
                                'core-function
                                #:producer 'scheme-lower
                                #:views '(sexp summary))
          (ci:make-facet-schema 'global/core 'global 'one
                                'core-global
                                #:producer 'scheme-lower
                                #:views '(sexp summary))
          (ci:make-facet-schema 'module/core 'module 'one
                                'core-module-index
                                #:producer 'scheme-lower
                                #:views '(sexp summary))
          (ci:make-facet-schema 'program/core-index 'program 'one
                                'program-core-index
                                #:producer 'scheme-lower
                                #:views '(sexp summary))
          (ci:make-facet-schema 'scheme/meta 'function 'one
                                'scheme-function-meta
                                #:producer 'scheme-lower
                                #:views '(sexp summary)))])
    (ci:register-schema! store schema))
  (register-scheme-lower-views! session)
  (void))

(define (put-facet! session entity facet value)
  (ci:store-put! (session-store session)
                 (ci:info-key entity facet)
                 value
                 #:producer 'scheme-lower))

(define (put-function! session fid cf)
  (put-facet! session fid 'function/core cf)
  (define meta (cir:core-function-meta cf))
  (when meta
    (put-facet! session fid 'scheme/meta meta)))

(define (lower-scheme-module! session module-id legacy-core-module decl-ctx
                              #:function-id-for-label [fid-for-label #f]
                              #:global-id-for-label [gid-for-label #f]
                              #:entry-label [entry-label #f])
  (define-values (index globals funs)
    (legacy-core-module->core-parts
     legacy-core-module
     module-id
     #:function-id-for-label fid-for-label
     #:global-id-for-label gid-for-label
     #:entry-label entry-label))
  (for ([pair (in-list funs)])
    (put-function! session (car pair) (cdr pair)))
  (for ([pair (in-list globals)])
    (put-facet! session (car pair) 'global/core (cdr pair)))
  (put-facet! session module-id 'module/core index)
  (scheme-module-core-result
   module-id
   index
   (map car funs)
   (map car globals)
   funs
   globals))

(define (commit-scheme-start-function! session fid legacy-start-fun)
  (define cf (legacy-core-fun->core-function legacy-start-fun fid))
  (put-function! session fid cf)
  cf)

(define (commit-scheme-program-index! session program-id module-ids
                                      function-ids global-ids
                                      entry-label image-init-label)
  (define pci
    (cm:make-program-core-index
     program-id
     module-ids
     function-ids
     global-ids
     entry-label
     image-init-label))
  (put-facet! session program-id 'program/core-index pci)
  pci)
