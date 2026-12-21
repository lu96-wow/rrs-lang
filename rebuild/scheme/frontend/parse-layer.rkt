#lang racket/base

;; Layer S2 scheme parse translator: legacy raw scheme module -> typed
;; scheme-function-ast / scheme-global-ast facets.

(provide register-parse-facets!
         parse-scheme-module!
         (struct-out scheme-parse-result))

(require racket/list
         (prefix-in ci: "../../core/info/api.rkt")
         (prefix-in old: "../../compat/scheme/compiler/datum.rkt")
         "../../driver/session.rkt"
         "../records.rkt"
         "bridge-data.rkt"
         "declare-layer.rkt"
         "views.rkt")

(struct scheme-parse-result
  (module-id raw-module local-id-table function-label->fid global-label->gid
   typed-functions typed-globals)
  #:transparent)

(define (register-parse-facets! session)
  (define store (session-store session))
  (for ([schema
         (list
          (ci:make-facet-schema 'scheme/raw-ast 'function 'one
                                'scheme-function-ast
                                #:producer 'scheme-parse
                                #:views '(sexp summary))
          (ci:make-facet-schema 'scheme/raw-init 'global 'one
                                'scheme-global-ast
                                #:producer 'scheme-parse
                                #:views '(sexp summary)))])
    (ci:register-schema! store schema))
  (register-scheme-parse-views! session)
  (void))

(define (put-facet! session entity facet value)
  (ci:store-put! (session-store session)
                 (ci:info-key entity facet)
                 value
                 #:producer 'scheme-parse))

(define (lookup-label table label fallback)
  (cond
    [(and table (hash-has-key? table (label-key label)))
     (hash-ref table (label-key label))]
    [else (fallback)]))

(define (parse-scheme-module! session module-id raw-module decl-ctx
                              #:global-id-for-label [gid-for-label #f])
  ;; Collect all local keys into a module-wide table so closure analysis can
  ;; resolve free/mutated/boxed local ids deterministically.
  (define local-table (make-hash))
  (define function-label->fid (make-hash))
  (define global-label->gid (make-hash))

  (define typed-functions
    (parameterize ([current-local-id-table local-table])
      (for/list ([fun (in-list (old:scheme-module-funs raw-module))])
        (define label (old:scheme-fun-label fun))
        (define fid
          (lookup-label
           (scheme-decl-context-fun-label->fid decl-ctx)
           label
           (lambda () (synthetic-label-function-id module-id label))))
        (hash-set! function-label->fid (label-key label) fid)
        (define ast (legacy-scheme-fun->typed-function-ast fid fun))
        (put-facet! session fid 'scheme/raw-ast ast)
        ast)))

  (define typed-globals
    (parameterize ([current-local-id-table local-table])
      (for/list ([g (in-list (old:scheme-module-globals raw-module))])
        (define label (old:scheme-global-label g))
        (define gid
          (or (and gid-for-label (gid-for-label label))
              (lookup-label
               (scheme-decl-context-global-label->gid decl-ctx)
               label
               (lambda () (synthetic-label-global-id module-id label)))))
        (hash-set! global-label->gid (label-key label) gid)
        (define sid (ci:global-id-symbol gid))
        (define init-fid
          (ci:make-function-id
           module-id
           (ci:make-symbol-id
            module-id 'value 'runtime
            (string->symbol
             (format "#%scheme-global-init:~a"
                     (ci:symbol-id-defined-sym sid))))))
        (define ast
          (legacy-scheme-global->typed-global-ast gid init-fid g))
        (put-facet! session gid 'scheme/raw-init ast)
        ast)))

  (scheme-parse-result module-id raw-module local-table
                       function-label->fid global-label->gid
                       typed-functions typed-globals))
