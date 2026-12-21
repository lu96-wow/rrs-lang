#lang racket/base

;; Module identity, reader drafts, protocol forms, module graph, macro
;; interfaces, and binding projections.

(provide (struct-out module-header)
         (struct-out module-draft)
         (struct-out protocol-form)
         (struct-out source-deps)
         (struct-out module-node)
         (struct-out require-spec)
         (struct-out require-edge)
         (struct-out module-graph)
         (struct-out module-protocol)
         (struct-out protocol-require-result)
         (struct-out protocol-provide-result)
         (struct-out expanded-module)
         (struct-out binding-def)
         (struct-out module-binding-index)
         (struct-out language-binding-index)
         (struct-out macro-def)
         (struct-out macro-export)
         (struct-out macro-import)
         (struct-out macro-interface)
         (struct-out export-decl)
         (struct-out import-decl)
         (struct-out declaration-index)
         (struct-out module-entry)
         (struct-out module-core-index)
         (struct-out program-core-index)
         make-module-header make-module-draft make-protocol-form make-source-deps
         make-module-node make-require-edge make-module-graph
         make-module-protocol make-expanded-module
         make-binding-def make-module-binding-index make-language-binding-index
         make-macro-def make-macro-export make-macro-import make-macro-interface
         make-export-decl make-import-decl make-declaration-index
         make-module-entry make-module-core-index make-program-core-index)

(require "info/api.rkt"
         "syntax.rkt")

(struct module-header
  (module-id source-id header-srcloc default-less?) #:transparent)

(struct module-draft
  (module-id header tree-id form-ids) #:transparent)

(struct protocol-form
  (kind form-id srcloc raw-head resolved-paths) #:transparent)

(struct source-deps (deps entry?) #:transparent)

(struct module-node
  (module-id lang source-srcloc require-form-ids provide-form-ids) #:transparent)

(struct require-spec (kind paths raw) #:transparent)

(struct require-edge
  (from to form-id spec phase origin replace? form-index srcloc) #:transparent)

(struct module-graph
  (source-order nodes require-edges) #:transparent)

(struct module-protocol
  (module-id requires provides) #:transparent)

(struct protocol-require-result
  (form-id paths origin replace? imports) #:transparent)

(struct protocol-provide-result
  (form-id origin replace? exports) #:transparent)

(struct expanded-module
  (module-id form-ids syntax-tree) #:transparent)

(struct binding-def
  (id space hname scope-set kind payload-id source-srcloc origin) #:transparent)

(struct module-binding-index
  (module-scope bindings binding-by-hname) #:transparent)

(struct macro-def
  (hname phase kind scope-set srcloc origin transformer-id) #:transparent)

(struct macro-export (name hname space phase origin) #:transparent)
(struct macro-import (local-name hname space phase source-module origin)
  #:transparent)

(struct macro-interface (module-id exports imports) #:transparent)

;; Language-level declaration/exports/imports
(struct export-decl (name space symbol-id origin) #:transparent)
(struct import-decl (local-name space symbol-id source-module export-name srcloc origin)
  #:transparent)

(struct declaration-index
  (module-id symbols funs globals types structs) #:transparent)

(struct module-entry (module-id entry-function) #:transparent)

(struct module-core-index
  (module-id global-ids function-ids entry-label image-init-label) #:transparent)

(struct program-core-index
  (program-id module-ids function-ids global-ids entry-label image-init-label)
  #:transparent)

(define (make-module-header mid sid loc default-less?)
  (module-header mid sid loc default-less?))
(define (make-module-draft mid header tree-id form-ids)
  (module-draft mid header tree-id form-ids))
(define (make-protocol-form kind form-id srcloc raw-head resolved-paths)
  (protocol-form kind form-id srcloc raw-head resolved-paths))
(define (make-source-deps deps [entry? #f]) (source-deps deps entry?))
(define (make-module-node mid lang srcloc reqs provs)
  (module-node mid lang srcloc reqs provs))
(define (make-require-edge from to form-id spec phase origin replace? idx srcloc)
  (require-edge from to form-id spec phase origin replace? idx srcloc))
(define (make-module-graph order nodes edges) (module-graph order nodes edges))
(define (make-module-protocol mid reqs provs) (module-protocol mid reqs provs))
(define (make-expanded-module mid form-ids tree)
  (expanded-module mid form-ids tree))
(define (make-binding-def id space hname scope-set kind payload-id loc origin)
  (binding-def id space hname scope-set kind payload-id loc origin))
(define (make-module-binding-index scope bindings by-hname)
  (module-binding-index scope bindings by-hname))
(struct language-binding-index (module-id entries) #:transparent)
(define (make-language-binding-index mid entries)
  (language-binding-index mid entries))
(define (make-macro-def hname phase kind scope-set loc origin transformer-id)
  (macro-def hname phase kind scope-set loc origin transformer-id))
(define (make-macro-export name hname space phase origin)
  (macro-export name hname space phase origin))
(define (make-macro-import local-name hname space phase source-module origin)
  (macro-import local-name hname space phase source-module origin))
(define (make-macro-interface mid exports imports)
  (macro-interface mid exports imports))
(define (make-export-decl name space symbol-id origin)
  (export-decl name space symbol-id origin))
(define (make-import-decl local-name space symbol-id source-module export-name loc origin)
  (import-decl local-name space symbol-id source-module export-name loc origin))
(define (make-declaration-index mid symbols funs globals types structs)
  (declaration-index mid symbols funs globals types structs))
(define (make-module-entry mid entry) (module-entry mid entry))
(define (make-module-core-index mid globals funs entry init)
  (module-core-index mid globals funs entry init))
(define (make-program-core-index pid mids funs globals entry init)
  (program-core-index pid mids funs globals entry init))
