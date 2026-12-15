#lang racket/base

;; spec/binding/example.rkt — one 3-module scenario, expressed as explicit data.
;;
;; This file only constructs data and calls the pure passes.  It asserts
;; nothing.  `golden.rkt` compares the products; `dump.rkt` prints them.

(provide ;; scope-sets, so tests can write expected datums
         lib-base mid-base app-base conflict-base intro
         ;; the products, in stage order
         ex-lib-macro-def-reqs ex-lib-value-def-reqs ex-lib-def-reqs
         ex-lib-bindings ex-lib-defined-table
         ex-lib-provide-req ex-lib-exports ex-lib-iface
         ex-mid-require-reqs ex-mid-imports ex-mid-defs ex-mid-provide-req
         ex-mid-exports ex-mid-iface
         ex-app-def-reqs ex-app-bindings ex-app-defined-table ex-app-require-reqs ex-app-imports
         ex-app-effective-defs ex-app-provide-req ex-app-exports ex-app-iface
         ;; focused products
         ex-generated-bindings ex-generated-table
         ex-missing-diags ex-prelude-diags ex-unmatched-diags
         ex-conflict-diags ex-conflict-defs
         ex-replace-imports ex-replace-defs ex-replace-diags)

(require racket/list
         "../../common/api.rkt"
         "../legacy/spec.rkt"
         "../legacy/binding.rkt"
         "../legacy/interface.rkt")

;; ---------------------------------------------------------------------------
;; scopes and syntax helpers

(define scope-world (make-scope-world))
(define lib-scope (new-scope scope-world 'module))
(define mid-scope (new-scope scope-world 'module))
(define app-scope (new-scope scope-world 'module))

(define (module-base scope) (scope-set-add empty-scope-set scope))
(define (base-stx scopes) (stx '|base| scopes #f (hash)))
(define (id sym scopes) (stx sym scopes #f (hash)))
(define (form scopes d) (datum->syntax (base-stx scopes) d))

(define lib-base (module-base lib-scope))
(define mid-base (module-base mid-scope))
(define app-base (module-base app-scope))

(define (mk-require-req spec phase replace? form-index)
  (require-req spec
               (require-spec-paths spec)
               (require-spec-spaces spec)
               phase 'source replace? form-index))

(define (mk-provide-req specs replace? form-index [phase 0])
  (provide-req phase specs 'source replace? form-index))

;; ---------------------------------------------------------------------------
;; module lib
;;
;;   (module lib rt
;;     (define-syntax inc ...)      ; form 1, request produced by the expander
;;     (define-var (s64 base) 1)    ; form 2, request produced by the rt consumer
;;     (provide inc base))

;; The expander allocates the macro it sees, then the rt consumer continues with
;; the returned table for the value it sees.  `defined-table` is the only state
;; that crosses that split, and it is printable data.
(define ex-lib-macro-def-reqs
  (list (def-req 0 'macro (id 'inc lib-base) 1 'source)))

(define ex-lib-value-def-reqs
  (list (def-req 0 'value (id 'base lib-base) 2 'source)))

(define ex-lib-def-reqs (append ex-lib-macro-def-reqs ex-lib-value-def-reqs))

(define-values (ex-lib-macro-bindings ex-lib-defined-table-1)
  (assign-identities ex-lib-macro-def-reqs 'lib (scope-set-ids lib-base)))

(define-values (ex-lib-value-bindings ex-lib-defined-table)
  (assign-identities ex-lib-value-def-reqs 'lib (scope-set-ids lib-base)
                     ex-lib-defined-table-1))

(define ex-lib-bindings (append ex-lib-macro-bindings ex-lib-value-bindings))

(define ex-lib-declarations
  (hash (binding-event-hname (cadr ex-lib-bindings)) (declaration 'variable 's64)))

(define ex-lib-provide-req
  (mk-provide-req (map parse-provide-spec
                        (list (form lib-base 'inc)
                              (form lib-base 'base)))
                  #f 3))

(define-values (ex-lib-exports ex-lib-diags)
  (resolve-provides (list ex-lib-provide-req) ex-lib-bindings '()
                    empty-initial-env ex-lib-declarations))

(define ex-lib-iface (assemble-interface 'lib 'rt ex-lib-exports '()))

;; ---------------------------------------------------------------------------
;; module mid
;;
;;   (module mid rt
;;     (require lib)                ; form 1
;;     (provide (all-from-out lib))) ; form 2

(define ex-mid-require-reqs
  (list (mk-require-req (parse-require-spec 'lib) 0 #f 1)))

(define-values (ex-mid-imports ex-mid-defs ex-mid-import-diags)
  (resolve-imports ex-mid-require-reqs (hash 'lib ex-lib-iface) '()
                   (scope-set-ids mid-base) empty-initial-env))

(define ex-mid-provide-req
  (mk-provide-req (list (parse-provide-spec (form mid-base '(all-from-out lib)))) #f 2))

(define-values (ex-mid-exports ex-mid-provide-diags)
  (resolve-provides (list ex-mid-provide-req) ex-mid-defs ex-mid-imports empty-initial-env))

(define ex-mid-iface (assemble-interface 'mid 'rt ex-mid-exports ex-mid-imports))

;; ---------------------------------------------------------------------------
;; module app
;;
;;   (module app rt
;;     (require (only-in mid inc))   ; form 1
;;     (define-var (s64 n) (inc 1))          ; form 2
;;     (provide n))

(define ex-app-def-reqs
  (list (def-req 0 'value (id 'n app-base) 2 'source)))

(define-values (ex-app-bindings ex-app-defined-table)
  (assign-identities ex-app-def-reqs 'app (scope-set-ids app-base)))

(define ex-app-require-reqs
  (list (mk-require-req (parse-require-spec '(only-in mid inc)) 0 #f 1)))

(define-values (ex-app-imports ex-app-effective-defs ex-app-import-diags)
  (resolve-imports ex-app-require-reqs (hash 'mid ex-mid-iface) ex-app-bindings
                   (scope-set-ids app-base) empty-initial-env))

(define ex-app-provide-req
  (mk-provide-req (list (parse-provide-spec (form app-base 'n))) #f 3))

(define-values (ex-app-exports ex-app-provide-diags)
  (resolve-provides (list ex-app-provide-req) ex-app-effective-defs ex-app-imports
                    empty-initial-env
                    (hash (binding-event-hname (car ex-app-bindings))
                          (declaration 'variable 's64))))

(define ex-app-iface (assemble-interface 'app 'rt ex-app-exports ex-app-imports))

;; ---------------------------------------------------------------------------
;; identity allocation for a macro-introduced name

(define intro (new-scope scope-world 'macro))
(define intro-x (stx 'x (scope-set-add lib-base intro) #f (hash)))

(define-values (ex-generated-bindings ex-generated-table)
  (assign-identities (list (def-req 0 'value intro-x 9 'macro))
                     'lib (scope-set-ids lib-base)))

;; ---------------------------------------------------------------------------
;; focused diagnostics

(define diag-scope (new-scope scope-world 'module))
(define diag-base (module-base diag-scope))

(define-values (ex-missing-exports ex-missing-diags)
  (resolve-provides
   (list (mk-provide-req (list (parse-provide-spec (form diag-base 'nonexistent))) #f 1))
   '() '() empty-initial-env))

(define prelude-env (initial-env-add empty-initial-env 1 'macro 'cond 'prelude))

(define-values (ex-prelude-exports ex-prelude-diags)
  (resolve-provides
   (list (mk-provide-req (list (parse-provide-spec (form diag-base 'cond))) #f 1))
   '() '() prelude-env))

(define-values (ex-unmatched-imports ex-unmatched-defs ex-unmatched-diags)
  (resolve-imports
   (list (mk-require-req (parse-require-spec '(only-in mid nope)) 0 #f 1))
   (hash 'mid ex-mid-iface) '()
   (scope-set-ids diag-base) empty-initial-env))

;; import vs local definition; then the same conflict with (replace (require ...))

(define conflict-scope (new-scope scope-world 'module))
(define conflict-base (module-base conflict-scope))

(define conflict-defs
  (list (binding-event 0 'macro (make-module-hname 'macro 'lib 0 'inc 'inc)
                       'inc (scope-set-ids conflict-base) 1 'source #f)))

(define-values (ex-conflict-imports ex-conflict-defs ex-conflict-diags)
  (resolve-imports (list (mk-require-req (parse-require-spec 'lib) 0 #f 2))
                   (hash 'lib ex-lib-iface) conflict-defs
                   (scope-set-ids conflict-base) empty-initial-env))

(define-values (ex-replace-imports ex-replace-defs ex-replace-diags)
  (resolve-imports (list (mk-require-req (parse-require-spec 'lib) 0 #t 2))
                   (hash 'lib ex-lib-iface) conflict-defs
                   (scope-set-ids conflict-base) empty-initial-env))
