#lang racket/base

;; Layer 2 check translator.

(provide register-check-facets!
         check-module!)

(require racket/list
         (prefix-in ci: "../../core/info/api.rkt")
         (prefix-in cast: "../../core/ast.rkt")
         (prefix-in old: "../../compat/frontend/datum.rkt")
         (prefix-in legacy-check: "../../compat/frontend/check.rkt")
         "../../driver/session.rkt"
         "bridge-data.rkt"
         "views.rkt")

(define (register-check-facets! session)
  (define store (session-store session))
  (ci:register-schema!
   store
   (ci:make-facet-schema 'function/typed-ast 'function 'one
                         'typed-function-ast
                         #:producer 'rt-check
                         #:views '(sexp summary)))
  (register-check-views! session)
  (void))

(define (put-facet! session entity facet value producer)
  (ci:store-put! (session-store session)
                 (ci:info-key entity facet)
                 value
                 #:producer producer))

(define (find-fun-decl-by-label decls label)
  (findf (lambda (fd) (equal? (old:fun-decl-label fd) label))
         (old:rt-declarations-funs decls)))

(define (check-module! session module-id legacy-raw-module legacy-decls)
  (define-values (typed-module diags)
    (legacy-check:check-rt-module legacy-raw-module legacy-decls))
  (if (pair? diags)
      (values #f diags)
      (let* ([fr (field-resolver-from-declarations legacy-decls)]
             [l2s (let-values ([(l2s s2l) (label-map-from-declarations legacy-decls)]) l2s)])
        (for ([ltf (in-list (old:rt-module-funs typed-module))])
          (define label (old:typed-fun-label ltf))
          (define fd (find-fun-decl-by-label legacy-decls label))
          (unless fd
            (error 'check-module! "missing function declaration for ~s" label))
          (define sid (legacy-key->symbol-id (old:fun-decl-key fd) 'value))
          (define fid (ci:make-function-id module-id sid))
          (define fast
            (legacy-typed-fun->core-function-ast
             ltf fid #:field-resolver fr #:label->symbol-id l2s))
          (put-facet! session fid 'function/typed-ast
                      (cast:make-typed-function-ast fast)
                      'rt-check))
        ;; Checked globals carry finalized literal/expression types; keep the
        ;; single global init facet updated to the checked AST so downstream
        ;; storage/lowering can reconstruct typed globals from the store.
        (for ([lg (in-list (old:rt-module-globals typed-module))])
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
          (put-facet! session gid 'global/raw-init raw-init 'rt-check))
        (values typed-module '()))))
