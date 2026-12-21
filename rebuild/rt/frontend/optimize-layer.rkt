#lang racket/base

;; Layer 2 optimize translator and constant-function facet helpers.

(provide register-optimize-facets!
         optimize-module!
         const-funs-from-store)

(require racket/list
         (prefix-in ci: "../../core/info/api.rkt")
         (prefix-in cast: "../../core/ast.rkt")
         (prefix-in old: "../../compat/frontend/datum.rkt")
         (prefix-in legacy-optimize: "../../compat/frontend/optimize.rkt")
         (prefix-in legacy-const: "../../compat/frontend/optimize/const-fun.rkt")
         "../../driver/session.rkt"
         "bridge-data.rkt"
         "views.rkt")

(define (register-optimize-facets! session)
  (define store (session-store session))
  (for ([schema
         (list
          (ci:make-facet-schema 'function/optimized-ast 'function 'one
                                'optimized-function-ast
                                #:producer 'rt-optimize
                                #:views '(sexp summary))
          (ci:make-facet-schema 'function/constness 'function 'one
                                'constness-fact
                                #:producer 'rt-optimize
                                #:views '(sexp summary)))])
    (ci:register-schema! store schema))
  (register-optimize-views! session)
  (void))

(define (put-facet! session entity facet value)
  (ci:store-put! (session-store session)
                 (ci:info-key entity facet)
                 value
                 #:producer 'rt-optimize))

(define (find-fun-decl-by-label decls label)
  (findf (lambda (fd) (equal? (old:fun-decl-label fd) label))
         (old:rt-declarations-funs decls)))

(define (optimize-module! session module-id legacy-checked-module legacy-decls
                          #:const-funs [external-const-funs #f])
  (define optimized
    (legacy-optimize:optimize-rt-module
     legacy-checked-module
     legacy-decls
     #:const-funs external-const-funs))
  (let* ([fr (field-resolver-from-declarations legacy-decls)]
         [l2s (let-values ([(l2s s2l) (label-map-from-declarations legacy-decls)]) l2s)]
         [const-table
          (legacy-const:collect-constant-funs optimized)])
    (for ([ltf (in-list (old:rt-module-funs optimized))])
      (define label (old:typed-fun-label ltf))
      (define fd (find-fun-decl-by-label legacy-decls label))
      (unless fd
        (error 'optimize-module! "missing function declaration for ~s" label))
      (define sid (legacy-key->symbol-id (old:fun-decl-key fd) 'value))
      (define fid (ci:make-function-id module-id sid))
      (define fast
        (legacy-typed-fun->core-function-ast
         ltf fid #:field-resolver fr #:label->symbol-id l2s))
      (put-facet! session fid 'function/optimized-ast
                  (cast:make-optimized-function-ast fast))
      (define cf (hash-ref const-table label #f))
      (define fact
        (if cf
            (cast:make-constness-fact
             #t
             (legacy-const-datum->core
              (legacy-const:constant-fun-datum cf)))
            (cast:make-constness-fact #f #f)))
      (put-facet! session fid 'function/constness fact))
    (values optimized '())))

;; Rebuild the legacy label -> (const-fun datum arity) table from persisted
;; per-function constness facets for previously analyzed modules.
(define (const-funs-from-store store module-ids)
  (define table (make-hash))
  (for ([mid (in-list module-ids)])
    (define decls (legacy-declarations-from-store store mid))
    (when decls
      (for ([fd (in-list (local-fun-decls decls mid))])
        (define sid (legacy-key->symbol-id (old:fun-decl-key fd) 'value))
        (define fid (ci:make-function-id mid sid))
        (define fact (ci:store-get store fid 'function/constness))
        (when (and fact (cast:constness-fact-constant? fact))
          (define datum
            (core-const-datum->legacy (cast:constness-fact-value fact)))
          (define arity (length (old:fun-decl-param-types fd)))
          (hash-set! table (old:fun-decl-label fd)
                     (list 'const-fun datum arity))))))
  table)
