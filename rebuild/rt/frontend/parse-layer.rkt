#lang racket/base

;; Layer 2 parse translator.

(provide register-parse-facets!
         parse-module!)

(require racket/list
         (prefix-in ci: "../../core/info/api.rkt")
         (prefix-in cast: "../../core/ast.rkt")
         (prefix-in old: "../../compat/frontend/datum.rkt")
         (prefix-in legacy-parse: "../../compat/frontend/parse.rkt")
         "../../driver/session.rkt"
         "bridge-data.rkt"
         "views.rkt")

(define (register-parse-facets! session)
  (define store (session-store session))
  (for ([schema
         (list
          (ci:make-facet-schema 'function/raw-ast 'function 'one
                                'raw-function-ast
                                #:producer 'rt-parse
                                #:views '(sexp summary))
          (ci:make-facet-schema 'global/raw-init 'global 'one
                                'raw-init-ast
                                #:producer 'rt-parse
                                #:views '(sexp summary)))])
    (ci:register-schema! store schema))
  (register-parse-views! session)
  (void))

(define (put-facet! session entity facet value)
  (ci:store-put! (session-store session)
                 (ci:info-key entity facet)
                 value
                 #:producer 'rt-parse))

(define (find-fun-decl-by-label decls label)
  (findf (lambda (fd) (equal? (old:fun-decl-label fd) label))
         (old:rt-declarations-funs decls)))

(define (parse-module! session module-id legacy-mm legacy-decls scope-world)
  (define-values (raw-module diags)
    (legacy-parse:parse-rt-module legacy-mm legacy-decls
                                  #:scope-world scope-world))
  (if (pair? diags)
      (values #f diags)
      (let* ([fr (field-resolver-from-declarations legacy-decls)]
             [l2s (let-values ([(l2s s2l) (label-map-from-declarations legacy-decls)]) l2s)])
        (for ([ltf (in-list (old:rt-module-funs raw-module))])
          (define label (old:typed-fun-label ltf))
          (define fd (find-fun-decl-by-label legacy-decls label))
          (unless fd
            (error 'parse-module! "missing function declaration for ~s" label))
          (define sid (legacy-key->symbol-id (old:fun-decl-key fd) 'value))
          (define fid (ci:make-function-id module-id sid))
          (define fast
            (legacy-typed-fun->core-function-ast
             ltf fid #:field-resolver fr #:label->symbol-id l2s))
          (put-facet! session fid 'function/raw-ast
                      (cast:make-raw-function-ast fast)))
        (for ([lg (in-list (old:rt-module-globals raw-module))])
          (define key (old:rt-global-key lg))
          (define sid (legacy-key->symbol-id key 'value))
          (define gid (ci:make-global-id module-id sid))
          (define raw-init
            (legacy-init->core-raw-init
             module-id gid
             (old:rt-global-type lg)
             (old:rt-global-init lg)
             #:field-resolver fr
             #:label->symbol-id l2s))
          (put-facet! session gid 'global/raw-init raw-init))
        (values raw-module '()))))
