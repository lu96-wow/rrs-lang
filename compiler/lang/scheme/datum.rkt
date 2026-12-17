#lang racket/base

;; Scheme frontend data shapes (printable s-exp only).

(provide
 scheme-declarations? make-scheme-declarations
 scheme-declarations-path scheme-declarations-funs
 scheme-declarations-globals scheme-declarations-exports
 scheme-declarations-imports
 scheme-export-decl? make-scheme-export-decl
 scheme-export-decl-name scheme-export-decl-space scheme-export-decl-key
 scheme-import-decl? make-scheme-import-decl
 scheme-import-decl-local scheme-import-decl-space scheme-import-decl-key
 scheme-import-decl-kind scheme-import-decl-label
 scheme-import-decl-source-path scheme-import-decl-export-name
 scheme-imports? make-scheme-imports scheme-imports-bindings
 scheme-fun-decl? make-scheme-fun-decl
 scheme-fun-decl-key scheme-fun-decl-name scheme-fun-decl-label
 scheme-fun-decl-arity
 scheme-global-decl? make-scheme-global-decl
 scheme-global-decl-key scheme-global-decl-name scheme-global-decl-label
 scheme-module? make-scheme-module
 scheme-module-path scheme-module-funs scheme-module-globals
 scheme-fun? make-scheme-fun
 scheme-fun-label scheme-fun-name scheme-fun-formals scheme-fun-body
 scheme-fun-src
 scheme-formal? make-scheme-formal
 scheme-formal-key scheme-formal-name
 scheme-global? make-scheme-global
 scheme-global-label scheme-global-name scheme-global-init
 scheme-global-src
 s-lit? make-s-lit s-lit-src s-lit-datum
 s-local? make-s-local s-local-src s-local-key
 s-global? make-s-global s-global-src s-global-label
 s-prim? make-s-prim s-prim-src s-prim-name s-prim-args
 s-boundary? make-s-boundary s-boundary-src s-boundary-entry s-boundary-args
 s-prim-ref? make-s-prim-ref s-prim-ref-src s-prim-ref-name
 s-if? make-s-if s-if-src s-if-test s-if-then s-if-else
 s-begin? make-s-begin s-begin-src s-begin-exprs
 s-app? make-s-app s-app-src s-app-rator s-app-args
 s-lambda? make-s-lambda s-lambda-src s-lambda-formals s-lambda-body
 s-set-local? make-s-set-local s-set-local-src s-set-local-key s-set-local-rhs
 s-set-global? make-s-set-global s-set-global-src s-set-global-label
 s-set-global-rhs
 s-call? make-s-call s-call-src s-call-label s-call-args
 s-entry? make-s-entry s-entry-key s-entry-label
 s-analysis? make-s-analysis s-analysis-declarations s-analysis-module
 s-analysis-core s-analysis-entry)

(require racket/list
         "../../common/sexp.rkt")

;; ---------------------------------------------------------------------------
;; declarations

(define (scheme-declarations? x) (tagged-list? x 'scheme-declarations))
(define (make-scheme-declarations path funs globals exports imports)
  (list 'scheme-declarations
        (list 'path path)
        (list 'funs funs)
        (list 'globals globals)
        (list 'exports exports)
        (list 'imports imports)))
(define (scheme-declarations-path d) (tagged-field d 'path))
(define (scheme-declarations-funs d) (tagged-field d 'funs))
(define (scheme-declarations-globals d) (tagged-field d 'globals))
(define (scheme-declarations-exports d) (tagged-field d 'exports))
(define (scheme-declarations-imports d) (tagged-field d 'imports))

(define (scheme-export-decl? x) (tagged-list? x 'scheme-export-decl))
(define (make-scheme-export-decl name space key)
  (list 'scheme-export-decl name space key))
(define (scheme-export-decl-name e) (list-ref e 1))
(define (scheme-export-decl-space e) (list-ref e 2))
(define (scheme-export-decl-key e) (list-ref e 3))

(define (scheme-import-decl? x) (tagged-list? x 'scheme-import-decl))
(define (make-scheme-import-decl local space key kind label source-path export-name)
  (list 'scheme-import-decl local space key kind label source-path export-name))
(define (scheme-import-decl-local i) (list-ref i 1))
(define (scheme-import-decl-space i) (list-ref i 2))
(define (scheme-import-decl-key i) (list-ref i 3))
(define (scheme-import-decl-kind i) (list-ref i 4))
(define (scheme-import-decl-label i) (list-ref i 5))
(define (scheme-import-decl-source-path i) (list-ref i 6))
(define (scheme-import-decl-export-name i) (list-ref i 7))

;; Resolved scheme imports passed from the module-program projection into
;; declare.  Each binding is a `scheme-import-decl`.
(define (scheme-imports? x) (tagged-list? x 'scheme-imports))
(define (make-scheme-imports bindings)
  (list 'scheme-imports (list 'bindings bindings)))
(define (scheme-imports-bindings i) (tagged-field i 'bindings))

(define (scheme-fun-decl? x) (tagged-list? x 'scheme-fun-decl))
(define (make-scheme-fun-decl key name label arity)
  (list 'scheme-fun-decl key name label arity))
(define (scheme-fun-decl-key d) (list-ref d 1))
(define (scheme-fun-decl-name d) (list-ref d 2))
(define (scheme-fun-decl-label d) (list-ref d 3))
(define (scheme-fun-decl-arity d) (list-ref d 4))

(define (scheme-global-decl? x) (tagged-list? x 'scheme-global-decl))
(define (make-scheme-global-decl key name label)
  (list 'scheme-global-decl key name label))
(define (scheme-global-decl-key d) (list-ref d 1))
(define (scheme-global-decl-name d) (list-ref d 2))
(define (scheme-global-decl-label d) (list-ref d 3))

;; ---------------------------------------------------------------------------
;; raw parsed module

(define (scheme-module? x) (tagged-list? x 'scheme-module))
(define (make-scheme-module path funs globals)
  (list 'scheme-module (list 'path path) (list 'funs funs)
        (list 'globals globals)))
(define (scheme-module-path m) (tagged-field m 'path))
(define (scheme-module-funs m) (tagged-field m 'funs))
(define (scheme-module-globals m) (tagged-field m 'globals))

(define (scheme-fun? x) (tagged-list? x 'scheme-ast-fun))
(define (make-scheme-fun label name formals body src)
  (list 'scheme-ast-fun label name formals body src))
(define (scheme-fun-label f) (list-ref f 1))
(define (scheme-fun-name f) (list-ref f 2))
(define (scheme-fun-formals f) (list-ref f 3))
(define (scheme-fun-body f) (list-ref f 4))
(define (scheme-fun-src f) (list-ref f 5))

(define (scheme-formal? x) (tagged-list? x 'scheme-formal))
(define (make-scheme-formal key name) (list 'scheme-formal key name))
(define (scheme-formal-key f) (list-ref f 1))
(define (scheme-formal-name f) (list-ref f 2))

(define (scheme-global? x) (tagged-list? x 'scheme-ast-global))
(define (make-scheme-global label name init src)
  (list 'scheme-ast-global label name init src))
(define (scheme-global-label g) (list-ref g 1))
(define (scheme-global-name g) (list-ref g 2))
(define (scheme-global-init g) (list-ref g 3))
(define (scheme-global-src g) (list-ref g 4))

;; ---------------------------------------------------------------------------
;; raw expression AST

(define (s-lit? x) (tagged-list? x 's-lit))
(define (make-s-lit src datum) (list 's-lit src datum))
(define (s-lit-src x) (list-ref x 1))
(define (s-lit-datum x) (list-ref x 2))

(define (s-local? x) (tagged-list? x 's-local))
(define (make-s-local src key) (list 's-local src key))
(define (s-local-src x) (list-ref x 1))
(define (s-local-key x) (list-ref x 2))

(define (s-global? x) (tagged-list? x 's-global))
(define (make-s-global src label) (list 's-global src label))
(define (s-global-src x) (list-ref x 1))
(define (s-global-label x) (list-ref x 2))

(define (s-prim-ref? x) (tagged-list? x 's-prim-ref))
(define (make-s-prim-ref src name) (list 's-prim-ref src name))
(define (s-prim-ref-src x) (list-ref x 1))
(define (s-prim-ref-name x) (list-ref x 2))

(define (s-if? x) (tagged-list? x 's-if))
(define (make-s-if src test then else) (list 's-if src test then else))
(define (s-if-src x) (list-ref x 1))
(define (s-if-test x) (list-ref x 2))
(define (s-if-then x) (list-ref x 3))
(define (s-if-else x) (list-ref x 4))

(define (s-begin? x) (tagged-list? x 's-begin))
(define (make-s-begin src exprs) (list 's-begin src exprs))
(define (s-begin-src x) (list-ref x 1))
(define (s-begin-exprs x) (list-ref x 2))

(define (s-app? x) (tagged-list? x 's-app))
(define (make-s-app src rator args) (list 's-app src rator args))
(define (s-app-src x) (list-ref x 1))
(define (s-app-rator x) (list-ref x 2))
(define (s-app-args x) (list-ref x 3))

(define (s-lambda? x) (tagged-list? x 's-lambda))
(define (make-s-lambda src formals body) (list 's-lambda src formals body))
(define (s-lambda-src x) (list-ref x 1))
(define (s-lambda-formals x) (list-ref x 2))
(define (s-lambda-body x) (list-ref x 3))

(define (s-set-local? x) (tagged-list? x 's-set-local))
(define (make-s-set-local src key rhs) (list 's-set-local src key rhs))
(define (s-set-local-src x) (list-ref x 1))
(define (s-set-local-key x) (list-ref x 2))
(define (s-set-local-rhs x) (list-ref x 3))

(define (s-set-global? x) (tagged-list? x 's-set-global))
(define (make-s-set-global src label rhs) (list 's-set-global src label rhs))
(define (s-set-global-src x) (list-ref x 1))
(define (s-set-global-label x) (list-ref x 2))
(define (s-set-global-rhs x) (list-ref x 3))

(define (s-call? x) (tagged-list? x 's-call))
(define (make-s-call src label args) (list 's-call src label args))
(define (s-call-src x) (list-ref x 1))
(define (s-call-label x) (list-ref x 2))
(define (s-call-args x) (list-ref x 3))

(define (s-prim? x) (tagged-list? x 's-prim))
(define (make-s-prim src name args) (list 's-prim src name args))
(define (s-prim-src x) (list-ref x 1))
(define (s-prim-name x) (list-ref x 2))
(define (s-prim-args x) (list-ref x 3))

(define (s-boundary? x) (tagged-list? x 's-boundary))
(define (make-s-boundary src entry args) (list 's-boundary src entry args))
(define (s-boundary-src x) (list-ref x 1))
(define (s-boundary-entry x) (list-ref x 2))
(define (s-boundary-args x) (list-ref x 3))

;; ---------------------------------------------------------------------------
;; analysis result

(define (s-entry? x) (and (tagged-list? x 'scheme-entry) (= 3 (length x))))
(define (make-s-entry key label) (list 'scheme-entry key label))
(define (s-entry-key x) (list-ref x 1))
(define (s-entry-label x) (list-ref x 2))

(define (s-analysis? x) (tagged-list? x 'scheme-analysis))
(define (make-s-analysis decls raw core entry)
  (list 'scheme-analysis
        (list 'declarations decls)
        (list 'module raw)
        (list 'core core)
        (list 'entry entry)))
(define (s-analysis-declarations a) (tagged-field a 'declarations))
(define (s-analysis-module a) (tagged-field a 'module))
(define (s-analysis-core a) (tagged-field a 'core))
(define (s-analysis-entry a) (tagged-field a 'entry))
