#lang racket/base

;; Layer S2 scheme closure translator: raw scheme module -> typed closure
;; analysis facets (module-level scheme/closures + per-function scheme/closure).

(provide register-closure-facets!
         closure-scheme-module!)

(require racket/list
         (prefix-in ci: "../../core/info/api.rkt")
         (prefix-in old: "../../compat/scheme/compiler/datum.rkt")
         (prefix-in ccl: "../../compat/scheme/compiler/closure.rkt")
         "../../driver/session.rkt"
         "../records.rkt"
         "bridge-data.rkt"
         "declare-layer.rkt"
         "parse-layer.rkt"
         "views.rkt")

(define (register-closure-facets! session)
  (define store (session-store session))
  (for ([schema
         (list
          (ci:make-facet-schema 'scheme/closures 'module 'one
                                'scheme-closure-info
                                #:producer 'scheme-closure
                                #:views '(sexp summary))
          (ci:make-facet-schema 'scheme/closure 'function 'one
                                '(or scheme-lambda-info
                                     scheme-case-clause-info
                                     scheme-case-lambda-info
                                     scheme-closure-info)
                                #:producer 'scheme-closure
                                #:views '(sexp summary)))])
    (ci:register-schema! store schema))
  (register-scheme-closure-views! session)
  (void))

(define (put-facet! session entity facet value)
  (ci:store-put! (session-store session)
                 (ci:info-key entity facet)
                 value
                 #:producer 'scheme-closure))

(define (core-label->fid label fid-for-label module-id)
  (define legacy-label (core-label->legacy-label label))
  (or (and fid-for-label (fid-for-label legacy-label))
      (synthetic-label-function-id module-id legacy-label)))

(define (closure-scheme-module! session module-id raw-module parse-result
                                #:function-id-for-label [fid-for-label #f])
  (define store (session-store session))
  (define table (scheme-parse-result-local-id-table parse-result))
  (define raw-funs (old:scheme-module-funs raw-module))
  ;; Resolve a fallback owner function-id deterministically from the first raw
  ;; function if there is one, otherwise a synthetic module anonymous id.
  (define raw-fallback-fid
    (if (pair? raw-funs)
        (let* ([label (old:scheme-fun-label (car raw-funs))]
               [fid
                (or (and fid-for-label (fid-for-label label))
                    (hash-ref (scheme-parse-result-function-label->fid parse-result)
                              (label-key label)
                              #f)
                    (synthetic-label-function-id module-id label))])
          fid)
        (synthetic-label-function-id module-id '(anonymous))))

  (define legacy-ctx (ccl:analyze-scheme-closures raw-module))
  (define raw-typed
    (legacy-closure-context->typed
     legacy-ctx
     #:fallback-function-id raw-fallback-fid
     #:local-id-table table
     #:candidate-keys (hash-keys table)))

  (define lambdas
    (for/list ([li (in-list (scheme-closure-info-lambdas raw-typed))])
      (define fid (core-label->fid (scheme-lambda-info-label li)
                                   fid-for-label
                                   module-id))
      (struct-copy scheme-lambda-info li [function-id fid])))

  (define case-lambdas
    (for/list ([cli (in-list (scheme-closure-info-case-lambdas raw-typed))])
      (define clauses
        (for/list ([cl (in-list (scheme-case-lambda-info-clauses cli))])
          (define fid (core-label->fid (scheme-case-clause-info-label cl)
                                       fid-for-label
                                       module-id))
          (struct-copy scheme-case-clause-info cl [function-id fid])))
      (struct-copy scheme-case-lambda-info cli [clauses clauses])))

  (define closure-info
    (scheme-closure-info
     (scheme-closure-info-boxed-local-ids raw-typed)
     (scheme-closure-info-mutated-local-ids raw-typed)
     lambdas
     case-lambdas))

  (put-facet! session module-id 'scheme/closures closure-info)

  ;; Module functions receive the module-wide closure analysis; closure lambda
  ;; and case-clause functions receive their specific typed records.
  (for ([fun (in-list raw-funs)])
    (define label (old:scheme-fun-label fun))
    (define fid
      (or (hash-ref (scheme-parse-result-function-label->fid parse-result)
                    (label-key label)
                    #f)
          (and fid-for-label (fid-for-label label))
          (synthetic-label-function-id module-id label)))
    (put-facet! session fid 'scheme/closure closure-info))
  (for ([li (in-list lambdas)])
    (define fid (scheme-lambda-info-function-id li))
    (when fid
      (put-facet! session fid 'scheme/closure li)))
  (for ([cli (in-list case-lambdas)])
    (for ([cl (in-list (scheme-case-lambda-info-clauses cli))])
      (define fid (scheme-case-clause-info-function-id cl))
      (when fid
        (put-facet! session fid 'scheme/closure cl))))

  closure-info)
