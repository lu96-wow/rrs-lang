#lang racket/base

;; rt module/declaration/import data shapes and declaration lookups.

(provide
 rt-module? make-rt-module
 rt-module-path rt-module-globals rt-module-funs rt-module-consts
 rt-global? make-rt-global
 rt-global-key rt-global-label rt-global-type rt-global-init
 rt-const? make-rt-const
 rt-const-key rt-const-name rt-const-type rt-const-init
 const-decl? make-const-decl const-decl-key const-decl-name const-decl-type
 rt-declarations? make-rt-declarations
 rt-declarations-path rt-declarations-types rt-declarations-funs
 rt-declarations-globals rt-declarations-consts rt-declarations-structs
 rt-declarations-exports rt-declarations-imports rt-declarations-boundaries
 boundary-decl? make-boundary-decl
 boundary-decl-key boundary-decl-name boundary-decl-label
 boundary-decl-params boundary-decl-ret boundary-decl-flags
 type-decl? make-type-decl type-decl-key type-decl-name type-decl-type
 export-decl? make-export-decl export-decl-name export-decl-space export-decl-key
 import-decl? make-import-decl import-decl-name import-decl-space import-decl-key
 rt-imports? make-rt-imports
 rt-imports-bindings rt-imports-funs rt-imports-globals rt-imports-consts
 rt-imports-types rt-imports-structs rt-imports-boundaries
 fun-decl? make-fun-decl
 fun-decl-key fun-decl-label fun-decl-ret fun-decl-param-types
 entry-function? make-entry-function
 entry-function-key entry-function-label
 global-decl? make-global-decl
 global-decl-key global-decl-label global-decl-type
 struct-decl? make-struct-decl
 struct-decl-key struct-decl-size struct-decl-align struct-decl-fields
 decl-fun decl-global decl-struct struct-field-offset)

(require racket/list
         "../../../common/sexp.rkt")

;; declarations

(define (rt-module? x) (tagged-list? x 'rt-module))
(define (make-rt-module path globals funs [consts '()])
  (list 'rt-module
        (list 'path path)
        (list 'globals globals)
        (list 'consts consts)
        (list 'funs funs)))
(define (rt-module-path m) (tagged-field m 'path))
(define (rt-module-globals m) (tagged-field m 'globals))
(define (rt-module-funs m) (tagged-field m 'funs))
(define (rt-module-consts m) (tagged-field m 'consts))

(define (rt-global? x) (tagged-list? x 'rt-global))
(define (make-rt-global key label type init)
  (list 'rt-global key label type init))
(define (rt-global-key g) (list-ref g 1))
(define (rt-global-label g) (list-ref g 2))
(define (rt-global-type g) (list-ref g 3))
(define (rt-global-init g) (list-ref g 4))

;; Module-level compile-time constant declaration/entry.
;; Raw/typed modules carry `(rt-const key name type init)`; declarations carry
;; only the signature `(const-decl key name type)` for imports/type lookup.
(define (rt-const? x) (tagged-list? x 'rt-const))
(define (make-rt-const key name type init)
  (list 'rt-const key name type init))
(define (rt-const-key c) (list-ref c 1))
(define (rt-const-name c) (list-ref c 2))
(define (rt-const-type c) (list-ref c 3))
(define (rt-const-init c) (list-ref c 4))

(define (const-decl? x) (tagged-list? x 'const-decl))
(define (make-const-decl key name type)
  (list 'const-decl key name type))
(define (const-decl-key c) (list-ref c 1))
(define (const-decl-name c) (list-ref c 2))
(define (const-decl-type c) (list-ref c 3))

(define (rt-declarations? x) (tagged-list? x 'rt-declarations))
(define (make-rt-declarations path funs globals
                              [structs '()] [types '()]
                              [exports '()] [imports '()]
                              [boundaries '()] [consts '()])
  (list 'rt-declarations
        (list 'path path)
        (list 'types types)
        (list 'funs funs)
        (list 'globals globals)
        (list 'consts consts)
        (list 'structs structs)
        (list 'exports exports)
        (list 'imports imports)
        (list 'boundaries boundaries)))
(define (rt-declarations-path d) (tagged-field d 'path))
(define (rt-declarations-types d) (tagged-field d 'types))
(define (rt-declarations-funs d) (tagged-field d 'funs))
(define (rt-declarations-globals d) (tagged-field d 'globals))
(define (rt-declarations-consts d) (tagged-field d 'consts))
(define (rt-declarations-structs d) (tagged-field d 'structs))
(define (rt-declarations-exports d) (tagged-field d 'exports))
(define (rt-declarations-imports d) (tagged-field d 'imports))
(define (rt-declarations-boundaries d) (tagged-field d 'boundaries))

;; Source-level `(boundary-export ...)` declarations projected from an rt
;; module.  `key`/`label` identify the rt function, while params/ret/flags are
;; the scheme-facing conversion manifest.  The hidden trailing boundary-state
;; formal is always compiler-added and never appears in source formals.
(define (boundary-decl? x) (tagged-list? x 'boundary-decl))
(define (make-boundary-decl key name label params ret flags)
  (list 'boundary-decl key name label params ret flags))
(define (boundary-decl-key b) (list-ref b 1))
(define (boundary-decl-name b) (list-ref b 2))
(define (boundary-decl-label b) (list-ref b 3))
(define (boundary-decl-params b) (list-ref b 4))
(define (boundary-decl-ret b) (list-ref b 5))
(define (boundary-decl-flags b) (list-ref b 6))

(define (type-decl? x) (tagged-list? x 'type-decl))
(define (make-type-decl key name type) (list 'type-decl key name type))
(define (type-decl-key d) (list-ref d 1))
(define (type-decl-name d) (list-ref d 2))
(define (type-decl-type d) (list-ref d 3))

(define (export-decl? x) (tagged-list? x 'export))
(define (make-export-decl name space key) (list 'export name space key))
(define (export-decl-name e) (list-ref e 1))
(define (export-decl-space e) (list-ref e 2))
(define (export-decl-key e) (list-ref e 3))

(define (import-decl? x) (tagged-list? x 'import))
(define (make-import-decl name space key) (list 'import name space key))
(define (import-decl-name i) (list-ref i 1))
(define (import-decl-space i) (list-ref i 2))
(define (import-decl-key i) (list-ref i 3))

;; Resolved value/type imports passed from the module-program projection into
;; declare.  Each binding is `(local-name space key payload source-path
;; export-name)`; the declaration lists are the provider declarations needed by
;; parse/check/lower (and re-export).
(define (rt-imports? x) (tagged-list? x 'rt-imports))
(define (make-rt-imports bindings funs globals types structs
                         [boundaries '()] [consts '()])
  (list 'rt-imports
        (list 'bindings bindings)
        (list 'funs funs)
        (list 'globals globals)
        (list 'consts consts)
        (list 'types types)
        (list 'structs structs)
        (list 'boundaries boundaries)))
(define (rt-imports-bindings i) (tagged-field i 'bindings))
(define (rt-imports-funs i) (tagged-field i 'funs))
(define (rt-imports-globals i) (tagged-field i 'globals))
(define (rt-imports-consts i) (tagged-field i 'consts))
(define (rt-imports-types i) (tagged-field i 'types))
(define (rt-imports-structs i) (tagged-field i 'structs))
(define (rt-imports-boundaries i) (tagged-field i 'boundaries))

(define (fun-decl? x) (tagged-list? x 'fun-decl))
(define (make-fun-decl key label ret param-types)
  (list 'fun-decl key label ret param-types))
(define (fun-decl-key f) (list-ref f 1))
(define (fun-decl-label f) (list-ref f 2))
(define (fun-decl-ret f) (list-ref f 3))
(define (fun-decl-param-types f) (list-ref f 4))

(define (entry-function? x)
  (and (pair? x) (eq? (car x) 'entry-function) (= 3 (length x))))
(define (make-entry-function key label) (list 'entry-function key label))
(define (entry-function-key e) (list-ref e 1))
(define (entry-function-label e) (list-ref e 2))

(define (global-decl? x) (tagged-list? x 'global-decl))
(define (make-global-decl key label type)
  (list 'global-decl key label type))
(define (global-decl-key g) (list-ref g 1))
(define (global-decl-label g) (list-ref g 2))
(define (global-decl-type g) (list-ref g 3))

(define (struct-decl? x) (tagged-list? x 'struct-decl))
(define (make-struct-decl key size align fields)
  (list 'struct-decl key size align fields))
(define (struct-decl-key s) (list-ref s 1))
(define (struct-decl-size s) (list-ref s 2))
(define (struct-decl-align s) (list-ref s 3))
(define (struct-decl-fields s) (list-ref s 4))

(define (decl-fun d key)
  (findf (lambda (f) (equal? key (fun-decl-key f)))
         (rt-declarations-funs d)))

(define (decl-global d key)
  (findf (lambda (g) (equal? key (global-decl-key g)))
         (rt-declarations-globals d)))

(define (decl-struct d key)
  (findf (lambda (s) (equal? key (struct-decl-key s)))
         (rt-declarations-structs d)))

(define (struct-field-offset s field-key)
  (define p (findf (lambda (f) (equal? field-key (car f)))
                   (struct-decl-fields s)))
  (and p (cadr p)))
