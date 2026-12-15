#lang racket/base

;; Target macro-frontend data model, encoded as printable tagged lists.
;;
;; These shapes contain macro / phase information only.  They never carry a
;; language value/type/label binding, a language interface, or a language type.
;; Syntax objects and scope objects remain the syntax-layer leaves; `->datum`
;; views convert them to printable data.

(provide
 macro-program? make-macro-program macro-program
 macro-program-source-order macro-program-expansion-order
 macro-program-modules macro-program-module-graph
 macro-program-macro-graph macro-program-phase-store
 macro-module? make-macro-module macro-module
 macro-module-path macro-module-lang macro-module-scope macro-module-syntax
 macro-module-definitions macro-module-bindings macro-module-protocol
 macro-module-interface macro-module-source-form
 macro-def? make-macro-def macro-def
 macro-def-kind macro-def-phase macro-def-hname macro-def-name
 macro-def-scope-ids macro-def-form-index macro-def-origin
 macro-binding? make-macro-binding macro-binding
 macro-binding-kind macro-binding-phase macro-binding-hname macro-binding-name
 macro-binding-scope-ids macro-binding-form-index macro-binding-origin
 macro-binding-source-path
 macro-import? make-macro-import macro-import
 macro-import-name macro-import-kind macro-import-hname macro-import-phase
 macro-import-source-path
 macro-export? make-macro-export macro-export
 macro-export-name macro-export-kind macro-export-hname macro-export-phase
 macro-export-origin
 macro-protocol? make-macro-protocol macro-protocol
 macro-protocol-requires macro-protocol-provides
 macro-require? make-macro-require macro-require
 macro-require-form macro-require-paths macro-require-origin
 macro-require-replace? macro-require-imports
 macro-provide? make-macro-provide macro-provide
 macro-provide-form macro-provide-origin macro-provide-replace?
 macro-provide-exports
 macro-interface? make-macro-interface macro-interface
 macro-interface-path macro-interface-lang macro-interface-exports
 macro-interface-imports
 macro-program->datum
 macro-module->datum
 macro-def->datum
 macro-binding->datum
 macro-import->datum
 macro-export->datum
 macro-protocol->datum
 macro-require->datum
 macro-provide->datum
 macro-interface->datum
 hname->datum)

(require racket/list
         "../common/api.rkt"
         "../common/module-graph.rkt"
         "graph.rkt"
         "phase-store.rkt")

(define (macro-program? x) (tagged-list? x 'macro-program))
(define (make-macro-program source-order expansion-order modules
                            module-graph macro-graph phase-store)
  (list 'macro-program
        (list 'source-order source-order)
        (list 'expansion-order expansion-order)
        (list 'modules modules)
        (list 'module-graph module-graph)
        (list 'macro-graph macro-graph)
        (list 'phase-store phase-store)))
(define (macro-program-source-order p) (tagged-field p 'source-order))
(define (macro-program-expansion-order p) (tagged-field p 'expansion-order))
(define (macro-program-modules p) (tagged-field p 'modules))
(define (macro-program-module-graph p) (tagged-field p 'module-graph))
(define (macro-program-macro-graph p) (tagged-field p 'macro-graph))
(define (macro-program-phase-store p) (tagged-field p 'phase-store))

(define (macro-module? x) (tagged-list? x 'macro-module))
(define (make-macro-module path lang scope syntax definitions bindings protocol interface source-form)
  (list 'macro-module
        (list 'path path)
        (list 'lang lang)
        (list 'scope scope)
        (list 'syntax syntax)
        (list 'definitions definitions)
        (list 'bindings bindings)
        (list 'protocol protocol)
        (list 'interface interface)
        (list 'source-form source-form)))
(define (macro-module-path m) (tagged-field m 'path))
(define (macro-module-lang m) (tagged-field m 'lang))
(define (macro-module-scope m) (tagged-field m 'scope))
(define (macro-module-syntax m) (tagged-field m 'syntax))
(define (macro-module-definitions m) (tagged-field m 'definitions))
(define (macro-module-bindings m) (tagged-field m 'bindings))
(define (macro-module-protocol m) (tagged-field m 'protocol))
(define (macro-module-interface m) (tagged-field m 'interface))
(define (macro-module-source-form m) (tagged-field m 'source-form))

(define (macro-def? x) (tagged-list? x 'macro-def))
(define (make-macro-def kind phase hname name scope-ids form-index origin)
  (list 'macro-def kind phase hname name scope-ids form-index origin))
(define (macro-def-kind d) (list-ref d 1))
(define (macro-def-phase d) (list-ref d 2))
(define (macro-def-hname d) (list-ref d 3))
(define (macro-def-name d) (list-ref d 4))
(define (macro-def-scope-ids d) (list-ref d 5))
(define (macro-def-form-index d) (list-ref d 6))
(define (macro-def-origin d) (list-ref d 7))

(define (macro-binding? x) (tagged-list? x 'macro-binding))
(define (make-macro-binding kind phase hname name scope-ids form-index origin source-path)
  (list 'macro-binding kind phase hname name scope-ids form-index origin source-path))
(define (macro-binding-kind b) (list-ref b 1))
(define (macro-binding-phase b) (list-ref b 2))
(define (macro-binding-hname b) (list-ref b 3))
(define (macro-binding-name b) (list-ref b 4))
(define (macro-binding-scope-ids b) (list-ref b 5))
(define (macro-binding-form-index b) (list-ref b 6))
(define (macro-binding-origin b) (list-ref b 7))
(define (macro-binding-source-path b) (list-ref b 8))

(define (macro-import? x) (tagged-list? x 'macro-import))
(define (make-macro-import name kind hname phase source-path)
  (list 'macro-import name kind hname phase source-path))
(define (macro-import-name i) (list-ref i 1))
(define (macro-import-kind i) (list-ref i 2))
(define (macro-import-hname i) (list-ref i 3))
(define (macro-import-phase i) (list-ref i 4))
(define (macro-import-source-path i) (list-ref i 5))

(define (macro-export? x) (tagged-list? x 'macro-export))
(define (make-macro-export name kind hname phase origin)
  (list 'macro-export name kind hname phase origin))
(define (macro-export-name e) (list-ref e 1))
(define (macro-export-kind e) (list-ref e 2))
(define (macro-export-hname e) (list-ref e 3))
(define (macro-export-phase e) (list-ref e 4))
(define (macro-export-origin e) (list-ref e 5))

(define (macro-protocol? x) (tagged-list? x 'macro-protocol))
(define (make-macro-protocol requires provides)
  (list 'macro-protocol requires provides))
(define (macro-protocol-requires p) (list-ref p 1))
(define (macro-protocol-provides p) (list-ref p 2))

(define (macro-require? x) (tagged-list? x 'macro-require))
(define (make-macro-require form paths origin replace? imports)
  (list 'macro-require form paths origin replace? imports))
(define (macro-require-form r) (list-ref r 1))
(define (macro-require-paths r) (list-ref r 2))
(define (macro-require-origin r) (list-ref r 3))
(define (macro-require-replace? r) (list-ref r 4))
(define (macro-require-imports r) (list-ref r 5))

(define (macro-provide? x) (tagged-list? x 'macro-provide))
(define (make-macro-provide form origin replace? exports)
  (list 'macro-provide form origin replace? exports))
(define (macro-provide-form p) (list-ref p 1))
(define (macro-provide-origin p) (list-ref p 2))
(define (macro-provide-replace? p) (list-ref p 3))
(define (macro-provide-exports p) (list-ref p 4))

(define (macro-interface? x) (tagged-list? x 'macro-interface))
(define (make-macro-interface path lang exports imports)
  (list 'macro-interface path lang exports imports))
(define (macro-interface-path i) (list-ref i 1))
(define (macro-interface-lang i) (list-ref i 2))
(define (macro-interface-exports i) (list-ref i 3))
(define (macro-interface-imports i) (list-ref i 4))

(define macro-program make-macro-program)
(define macro-module make-macro-module)
(define macro-def make-macro-def)
(define macro-binding make-macro-binding)
(define macro-import make-macro-import)
(define macro-export make-macro-export)
(define macro-protocol make-macro-protocol)
(define macro-require make-macro-require)
(define macro-provide make-macro-provide)
(define macro-interface make-macro-interface)

;; ---------------------------------------------------------------------------
;; printable datum views (syntax/scope/hname converted to datum)

(define (macro-def->datum d)
  (list 'macro-def
        (macro-def-kind d)
        (macro-def-phase d)
        (hname->datum (macro-def-hname d))
        (macro-def-name d)
        (macro-def-scope-ids d)
        (macro-def-form-index d)
        (macro-def-origin d)))

(define (macro-binding->datum b)
  (list 'macro-binding
        (macro-binding-kind b)
        (macro-binding-phase b)
        (hname->datum (macro-binding-hname b))
        (macro-binding-name b)
        (macro-binding-scope-ids b)
        (macro-binding-form-index b)
        (macro-binding-origin b)
        (macro-binding-source-path b)))

(define (macro-import->datum i)
  (list 'macro-import
        (macro-import-name i)
        (macro-import-kind i)
        (hname->datum (macro-import-hname i))
        (macro-import-phase i)
        (macro-import-source-path i)))

(define (macro-export->datum e)
  (list 'macro-export
        (macro-export-name e)
        (macro-export-kind e)
        (hname->datum (macro-export-hname e))
        (macro-export-phase e)
        (macro-export-origin e)))

(define (macro-require->datum r)
  (list 'macro-require
        (stx->datum (macro-require-form r))
        (macro-require-paths r)
        (macro-require-origin r)
        (macro-require-replace? r)
        (map macro-import->datum (macro-require-imports r))))

(define (macro-provide->datum p)
  (list 'macro-provide
        (stx->datum (macro-provide-form p))
        (macro-provide-origin p)
        (macro-provide-replace? p)
        (map macro-export->datum (macro-provide-exports p))))

(define (macro-protocol->datum p)
  (list 'macro-protocol
        (map macro-require->datum (macro-protocol-requires p))
        (map macro-provide->datum (macro-protocol-provides p))))

(define (macro-interface->datum i)
  (list 'macro-interface
        (macro-interface-path i)
        (macro-interface-lang i)
        (map macro-export->datum (macro-interface-exports i))
        (map macro-import->datum (macro-interface-imports i))))

(define (macro-module->datum m)
  (list 'macro-module
        (list 'path (macro-module-path m))
        (list 'lang (macro-module-lang m))
        (list 'scope (scope-set-ids (macro-module-scope m)))
        (list 'syntax (map stx->datum (macro-module-syntax m)))
        (list 'definitions (map macro-def->datum (macro-module-definitions m)))
        (list 'bindings (map macro-binding->datum (macro-module-bindings m)))
        (list 'protocol (macro-protocol->datum (macro-module-protocol m)))
        (list 'interface (macro-interface->datum (macro-module-interface m)))
        (list 'source-form (stx->datum (macro-module-source-form m)))))

(define (macro-program->datum p)
  (list 'macro-program
        (macro-program-source-order p)
        (macro-program-expansion-order p)
        (for/list ([path (in-list (macro-program-source-order p))])
          (list path
                (macro-module->datum
                 (let ([p* (assoc path (macro-program-modules p))])
                   (and p* (cadr p*))))))
        (module-graph->datum (macro-program-module-graph p))
        (macro-graph->datum (macro-program-macro-graph p))
        (phase-store->datum (macro-program-phase-store p))))
