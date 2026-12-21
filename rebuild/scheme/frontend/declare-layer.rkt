#lang racket/base

;; Layer S2 scheme declaration translator: legacy scheme declarations ->
;; typed declaration facets + scheme-specific import/record facets.

(provide register-declare-facets!
         declare-scheme-module!
         (struct-out scheme-decl-context)
         label-key)

(require racket/list
         (prefix-in ci: "../../core/info/api.rkt")
         (prefix-in cm: "../../core/module.rkt")
         (prefix-in cdecl: "../../core/declaration.rkt")
         (prefix-in ct: "../../core/types.rkt")
         (prefix-in old: "../../compat/scheme/compiler/datum.rkt")
         (prefix-in cdeclare: "../../compat/scheme/compiler/declare.rkt")
         "../../driver/session.rkt"
         "../records.rkt"
         "bridge-data.rkt"
         "views.rkt")

;; Result of declaration translation, consumed by parse/closure/lower and
;; program layers.  Legacy declaration structures stay private to this module.
(struct scheme-decl-context
  (module-id
   legacy-decls
   fun-label->fid
   global-label->gid
   record-key->tid
   typed-funs
   typed-globals
   typed-records
   exports
   imports
   typed-imports
   entry
   entry-function-id)
  #:transparent)

(define (label-key label)
  (label-chain->key (legacy-label-chain label)))

(define (register-declare-facets! session)
  (define store (session-store session))
  (for ([schema
         (list
          (ci:make-facet-schema 'module/declarations 'module 'one
                                'declaration-index
                                #:producer 'scheme-declare
                                #:views '(sexp summary))
          (ci:make-facet-schema 'symbol/declaration 'symbol 'one
                                'symbol-declaration
                                #:producer 'scheme-declare
                                #:views '(sexp summary))
          (ci:make-facet-schema 'type/definition 'type 'one
                                'type-definition
                                #:producer 'scheme-declare
                                #:views '(sexp summary))
          (ci:make-facet-schema 'scheme/record-layout 'type 'one
                                'scheme-record-decl
                                #:producer 'scheme-declare
                                #:views '(sexp summary))
          (ci:make-facet-schema 'module/exports 'module 'collection
                                '(listof export-decl)
                                #:producer 'scheme-declare
                                #:views '(sexp summary))
          (ci:make-facet-schema 'module/imports 'module 'collection
                                '(listof import-decl)
                                #:producer 'scheme-declare
                                #:views '(sexp summary))
          (ci:make-facet-schema 'scheme/imports 'module 'collection
                                '(listof scheme-import-decl)
                                #:producer 'scheme-declare
                                #:views '(sexp summary))
          (ci:make-facet-schema 'module/entry 'module 'one
                                'module-entry
                                #:producer 'scheme-declare
                                #:views '(sexp summary))
          (ci:make-facet-schema 'binding/language 'module 'one
                                'language-binding-index
                                #:producer 'scheme-declare
                                #:views '(sexp summary)))])
    (ci:register-schema! store schema))
  (register-scheme-declare-views! session)
  (void))

(define (put-facet! session entity facet value #:deps [deps '()])
  (ci:store-put! (session-store session)
                 (ci:info-key entity facet)
                 value
                 #:producer 'scheme-declare
                 #:deps deps))

(define (dedupe-by-id xs key)
  (define seen (make-hash))
  (for/fold ([out '()]) ([x (in-list xs)])
    (define k (key x))
    (if (hash-has-key? seen k)
        out
        (begin
          (hash-set! seen k #t)
          (append out (list x))))))

(define (module-header-loc store module-id)
  (define h (ci:store-get store module-id 'module/header))
  (and h (cm:module-header-header-srcloc h)))

(define (declare-scheme-module! session module-id legacy-decls)
  (define store (session-store session))
  (define loc (module-header-loc store module-id))
  (define origin (and loc (ci:source-origin loc)))

  (define raw-funs (old:scheme-declarations-funs legacy-decls))
  (define raw-globals (old:scheme-declarations-globals legacy-decls))
  (define raw-types (old:scheme-declarations-types legacy-decls))
  (define raw-exports (old:scheme-declarations-exports legacy-decls))
  (define raw-imports (old:scheme-declarations-imports legacy-decls))

  (define typed-funs
    (for/list ([d (in-list raw-funs)])
      (legacy-scheme-fun-decl->typed module-id d loc origin)))
  (define typed-globals
    (for/list ([d (in-list raw-globals)])
      (legacy-scheme-global-decl->typed module-id d loc origin)))
  (define typed-records
    (for/list ([d (in-list raw-types)])
      (legacy-scheme-record-decl->typed module-id d loc origin)))

  (define fun-label->fid (make-hash))
  (for ([d (in-list typed-funs)]
        [raw (in-list raw-funs)])
    (define sid (scheme-fun-decl-symbol-id d))
    (define fid (ci:make-function-id module-id sid))
    (hash-set! fun-label->fid
               (label-key (old:scheme-fun-decl-label raw))
               fid))

  (define global-label->gid (make-hash))
  (for ([d (in-list typed-globals)]
        [raw (in-list raw-globals)])
    (define sid (scheme-global-decl-symbol-id d))
    (define gid (ci:make-global-id module-id sid))
    (hash-set! global-label->gid
               (label-key (old:scheme-global-decl-label raw))
               gid))

  (define record-key->tid (make-hash))
  (for ([d (in-list typed-records)]
        [raw (in-list raw-types)])
    (hash-set! record-key->tid
               (format "~s" (old:scheme-record-decl-key raw))
               (scheme-record-decl-type-id d)))

  (define core-exports
    (for/list ([e (in-list raw-exports)])
      (legacy-scheme-export-decl->core-export e loc origin)))

  (define typed-imports
    (for/list ([im (in-list raw-imports)])
      (legacy-scheme-import-decl->typed im loc origin)))

  (define core-imports
    (for/list ([im (in-list typed-imports)])
      (define sid (scheme-import-decl-symbol-id im))
      (cm:make-import-decl
       (scheme-import-decl-local-name im)
       (scheme-import-decl-space im)
       sid
       (or (scheme-import-decl-source-module im)
           (and sid (ci:symbol-id-module sid)))
       (or (scheme-import-decl-export-name im)
           (let ([d (ci:symbol-id-defined-sym sid)])
             (if (symbol? d) d (scheme-import-decl-local-name im))))
       (scheme-import-decl-srcloc im)
       (scheme-import-decl-origin im))))

  (define legacy-entry (cdeclare:scheme-declarations-entry legacy-decls))
  (define typed-entry (legacy-scheme-entry->typed legacy-entry))
  (define entry-fid
    (cond
      [(not typed-entry) #f]
      [(scheme-entry-entry-function typed-entry) => values]
      [else #f]))

  (define local-fun-sids (map scheme-fun-decl-symbol-id typed-funs))
  (define local-global-sids (map scheme-global-decl-symbol-id typed-globals))
  (define local-type-sids (map scheme-record-decl-symbol-id typed-records))
  (define import-sids
    (filter ci:symbol-id? (map scheme-import-decl-symbol-id typed-imports)))
  (define all-sids
    (dedupe-by-id (append local-fun-sids local-global-sids
                          local-type-sids import-sids)
                  values))
  (define type-ids (map scheme-record-decl-type-id typed-records))

  (define declaration-index
    (cm:make-declaration-index
     module-id
     all-sids
     local-fun-sids
     local-global-sids
     type-ids
     typed-records))

  ;; --- module/declarations ------------------------------------------------
  (put-facet! session module-id 'module/declarations declaration-index)

  ;; --- symbol/declaration -------------------------------------------------
  (for ([d (in-list typed-funs)])
    (define sid (scheme-fun-decl-symbol-id d))
    (put-facet!
     session sid 'symbol/declaration
     (cdecl:make-symbol-declaration
      sid
      (scheme-fun-decl-name d)
      'function
      (scheme-fun-decl-srcloc d)
      (scheme-fun-decl-origin d)
      d)))
  (for ([d (in-list typed-globals)])
    (define sid (scheme-global-decl-symbol-id d))
    (put-facet!
     session sid 'symbol/declaration
     (cdecl:make-symbol-declaration
      sid
      (scheme-global-decl-name d)
      'global
      (scheme-global-decl-srcloc d)
      (scheme-global-decl-origin d)
      d)))
  (for ([d (in-list typed-records)])
    (define sid (scheme-record-decl-symbol-id d))
    (put-facet!
     session sid 'symbol/declaration
     (cdecl:make-symbol-declaration
      sid
      (scheme-record-decl-name d)
      'type
      (scheme-record-decl-srcloc d)
      (scheme-record-decl-origin d)
      d)))
  ;; Imported symbols: do not clobber a provider module's own declaration
  ;; payload if it was already committed provider-first.
  (for ([im (in-list typed-imports)])
    (define sid (scheme-import-decl-symbol-id im))
    (when (and (ci:symbol-id? sid)
               (not (ci:store-has? store sid 'symbol/declaration)))
      (put-facet!
       session sid 'symbol/declaration
       (cdecl:make-symbol-declaration
        sid
        (scheme-import-decl-local-name im)
        'import
        (scheme-import-decl-srcloc im)
        (scheme-import-decl-origin im)
        im))))

  ;; --- type definitions / record layouts ----------------------------------
  (for ([d (in-list typed-records)])
    (define tid (scheme-record-decl-type-id d))
    (put-facet!
     session tid 'type/definition
     (ct:make-type-definition tid
                              (ct:make-struct-type tid)
                              (scheme-record-decl-srcloc d)
                              (scheme-record-decl-origin d)))
    (put-facet! session tid 'scheme/record-layout d))

  ;; --- exports / imports / entry ------------------------------------------
  (put-facet! session module-id 'module/exports core-exports)
  (put-facet! session module-id 'module/imports core-imports)
  (put-facet! session module-id 'scheme/imports typed-imports)
  (put-facet! session module-id 'module/entry
              (cm:make-module-entry module-id entry-fid))

  ;; --- language bindings (best effort wrapper) ----------------------------
  (define binding-entries
    (append
     (for/list ([d (in-list typed-funs)])
       (scheme-language-binding-entry
        (scheme-fun-decl-name d) 'value (scheme-fun-decl-symbol-id d)
        'function (scheme-fun-decl-srcloc d) (scheme-fun-decl-origin d)))
     (for/list ([d (in-list typed-globals)])
       (scheme-language-binding-entry
        (scheme-global-decl-name d) 'value (scheme-global-decl-symbol-id d)
        'global (scheme-global-decl-srcloc d) (scheme-global-decl-origin d)))
     (for/list ([d (in-list typed-records)])
       (scheme-language-binding-entry
        (scheme-record-decl-name d) 'type (scheme-record-decl-symbol-id d)
        'type (scheme-record-decl-srcloc d) (scheme-record-decl-origin d)))
     (for/list ([im (in-list typed-imports)])
       (scheme-language-binding-entry
        (scheme-import-decl-local-name im)
        (scheme-import-decl-space im)
        (scheme-import-decl-symbol-id im)
        'import
        (scheme-import-decl-srcloc im)
        (scheme-import-decl-origin im)))))
  (put-facet! session module-id 'binding/language
              (cm:make-language-binding-index module-id binding-entries))

  (scheme-decl-context
   module-id
   legacy-decls
   fun-label->fid
   global-label->gid
   record-key->tid
   typed-funs
   typed-globals
   typed-records
   core-exports
   core-imports
   typed-imports
   typed-entry
   entry-fid))
