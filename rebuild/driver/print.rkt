#lang racket/base

;; Deterministic printing/debug views built on the session view registry.
;;
;; Every projection here goes through `render-view` / the registered facet
;; views; no custom facet-value traversal is used for the printed payload.

(provide render-entity-facet
         print-session-facet
         render-layer
         print-layer
         print-session-layer
         render-store-pattern
         print-store
         print-store-pattern
         print-session-store
         facet-pattern->regexp
         matching-facets
         layer-facets
         layer-names
         parse-print-spec
         render-print-spec
         print-print-spec
         entity-kind-name
         resolve-entity-id)

(require racket/list
         racket/match
         racket/port
         racket/string
         (prefix-in ci: "../core/info/api.rkt")
         (prefix-in cir: "../core/ir.rkt")
         "../driver/session.rkt")

;; ---------------------------------------------------------------------------
;; layer facet ownership

(define layer-facet-table
  '((reader
     source/unit
     module/header
     module/draft
     module/protocol-forms
     module/deps
     syntax/tree)
    (macro
     module/expanded-syntax
     binding/scope
     macro/definitions
     macro/interface
     module/protocol
     module/graph
     expansion/order)
    (rt-declare
     module/declarations
     symbol/declaration
     type/definition
     struct/layout
     module/exports
     module/imports
     module/entry
     binding/language)
    (rt-parse
     function/raw-ast
     global/raw-init)
    (rt-check
     function/typed-ast)
    (rt-optimize
     function/optimized-ast
     function/constness)
    (rt-storage
     function/storage
     function/address-taken)
    (rt-lower
     function/core
     global/core
     module/core
     program/core-index)
    (backend
     function/final
     function/frame
     module/asm
     module/data
     module/metadata
     program/final-index
     program/asm
     program/data
     program/metadata)
    (world
     world/sections
     world/exports
     world/imports
     world/abi-layout
     world/artifact)
    (image
     image/plan
     image)))

(define (layer-names)
  (map car layer-facet-table))

(define (layer-facets layer)
  (define p (assq layer layer-facet-table))
  (and p (cdr p)))

(define (all-known-facets)
  (remove-duplicates (append* (map cdr layer-facet-table)) eq?))

;; ---------------------------------------------------------------------------
;; view registry bridge

(define (render-entity-facet session entity facet [view-id 'sexp]
                             #:view [kw-view #f])
  (define v (or kw-view view-id))
  (ci:render-view-datum (session-store session) entity facet v
                        #:registry (session-registry session)))

(define (write-datum-line out datum)
  (write datum out)
  (newline out))

(define (print-session-facet session entity facet
                             [view-id 'sexp]
                             [out (current-output-port)]
                             #:view [kw-view #f]
                             #:port [kw-port #f])
  (define v (or kw-view view-id))
  (define p (or kw-port out))
  (write-datum-line p (render-entity-facet session entity facet v))
  (void))

;; ---------------------------------------------------------------------------
;; deterministic store entry iteration

(define (entity-sort-key entity)
  (format "~s" (ci:entity-id->datum entity)))

(define (sorted-facet-entries store facet)
  (sort (ci:store-list store facet)
        string<?
        #:key (lambda (pair) (entity-sort-key (car pair)))))

;; ---------------------------------------------------------------------------
;; layer printing

(define (render-layer session layer [view-id 'sexp]
                      #:view [kw-view #f])
  (define v (or kw-view view-id))
  (define facets (layer-facets layer))
  (unless facets
    (error 'render-layer "unknown layer ~a (expected one of ~a)"
           layer (layer-names)))
  (define store (session-store session))
  (append*
   (for/list ([facet (in-list facets)])
     (for/list ([pair (in-list (sorted-facet-entries store facet))])
       (render-entity-facet session (car pair) facet v)))))

(define (print-layer session layer
                     [view-id 'sexp]
                     #:view [kw-view #f]
                     #:port [out (current-output-port)])
  (define v (or kw-view view-id))
  (for ([datum (in-list (render-layer session layer v))])
    (write-datum-line out datum))
  (void))

(define (print-session-layer session layer
                             [view-id 'sexp]
                             #:view [kw-view #f]
                             #:port [out (current-output-port)])
  (print-layer session layer view-id #:view kw-view #:port out))

;; ---------------------------------------------------------------------------
;; store facet pattern printing

(define (facet-pattern->regexp pattern)
  (define s
    (cond
      [(symbol? pattern) (symbol->string pattern)]
      [(string? pattern) pattern]
      [else (format "~a" pattern)]))
  (regexp
   (string-append
    "^"
    (apply string-append
           (for/list ([ch (in-string s)])
             (cond
               [(char=? ch #\*) ".*"]
               [(char=? ch #\?) "."]
               [else (regexp-quote (string ch))])))
    "$")))

(define (all-store-facets store)
  (remove-duplicates
   (append (map ci:info-key-facet (ci:store-all-keys store))
           (hash-keys (ci:compile-store-schemas store)))
   eq?))

(define (matching-facets session pattern)
  (define store (session-store session))
  (define rx (facet-pattern->regexp pattern))
  (sort (filter (lambda (facet)
                  (regexp-match? rx (symbol->string facet)))
                (all-store-facets store))
        string<?
        #:key symbol->string))

(define (render-store-pattern session pattern [view-id 'sexp]
                              #:view [kw-view #f])
  (define v (or kw-view view-id))
  (define store (session-store session))
  (append*
   (for/list ([facet (in-list (matching-facets session pattern))])
     (for/list ([pair (in-list (sorted-facet-entries store facet))])
       (render-entity-facet session (car pair) facet v)))))

(define (print-store session pattern
                     [view-id 'sexp]
                     #:view [kw-view #f]
                     #:port [out (current-output-port)])
  (define v (or kw-view view-id))
  (for ([datum (in-list (render-store-pattern session pattern v))])
    (write-datum-line out datum))
  (void))

(define (print-store-pattern session pattern
                             [view-id 'sexp]
                             #:view [kw-view #f]
                             #:port [out (current-output-port)])
  (print-store session pattern view-id #:view kw-view #:port out))

(define (print-session-store session pattern
                             [view-id 'sexp]
                             #:view [kw-view #f]
                             #:port [out (current-output-port)])
  (print-store session pattern view-id #:view kw-view #:port out))

;; ---------------------------------------------------------------------------
;; entity print requests: <entity-kind>:<entity-id>[:<facet>][@<view>]

(define (entity-kind-name e)
  (cond
    [(ci:source-id? e) 'source]
    [(ci:module-id? e) 'module]
    [(ci:symbol-id? e) 'symbol]
    [(ci:local-id? e) 'local]
    [(ci:type-id? e) 'type]
    [(ci:field-id? e) 'field]
    [(ci:function-id? e) 'function]
    [(ci:global-id? e) 'global]
    [(ci:ast-id? e) 'ast]
    [(ci:place-id? e) 'place]
    [(ci:syntax-tree-id? e) 'syntax-tree]
    [(ci:syntax-node-id? e) 'syntax-node]
    [(ci:program-id? e) 'program]
    [(ci:world-id? e) 'world]
    [(ci:image-id? e) 'image]
    [(ci:diagnostic-id? e) 'diagnostic]
    [else 'unknown]))

(define (last-index-of-string s ch)
  (let loop ([i (sub1 (string-length s))])
    (cond
      [(< i 0) #f]
      [(char=? (string-ref s i) ch) i]
      [else (loop (sub1 i))])))

(define (looks-like-facet? s)
  (or (regexp-match? #rx"^[a-z][a-z0-9-]*/[a-z0-9-]+$" s)
      (and (member (string->symbol s) (all-known-facets)) #t)))

(define (parse-print-spec spec)
  ;; Returns (list kind id facet-or-#f view-id-or-#f)
  (define at (last-index-of-string spec #\@))
  (define view-id
    (and at (string->symbol (substring spec (add1 at)))))
  (define core (if at (substring spec 0 at) spec))
  (define first-colon
    (let loop ([i 0])
      (cond
        [(>= i (string-length core)) #f]
        [(char=? (string-ref core i) #\:) i]
        [else (loop (add1 i))])))
  (unless first-colon
    (error 'parse-print-spec
           "expected <entity-kind>:<entity-id>[:<facet>][@<view>], got ~s" spec))
  (define kind (string->symbol (substring core 0 first-colon)))
  (define tail (substring core (add1 first-colon)))
  (define last-colon (last-index-of-string tail #\:))
  (define-values (id facet)
    (if (and last-colon
             (looks-like-facet? (substring tail (add1 last-colon))))
        (values (substring tail 0 last-colon)
                (string->symbol (substring tail (add1 last-colon))))
        (values tail #f)))
  (list kind id facet (or view-id 'sexp)))

(define (path->alias path)
  (cond
    [(path? path) (path->string path)]
    [(string? path) path]
    [(symbol? path) (symbol->string path)]
    [(list? path)
     (string-join (map (lambda (x) (format "~a" x)) path) "/")]
    [else (format "~a" path)]))

(define (chain-aliases chain)
  (list (format "~s" chain)
        (string-join (map (lambda (x) (format "~a" x)) chain) "/")
        (string-join (map (lambda (x) (format "~a" x)) chain) " ")))

(define (entity-aliases store entity)
  (define base
    (list (format "~s" (ci:entity-id->datum entity))
          (format "~a" (ci:entity-id->datum entity))))
  (define extra
    (cond
      [(ci:source-id? entity)
       (list (ci:source-id->display entity))]
      [(ci:module-id? entity)
       (define p (ci:module-id-path entity))
       (list (path->alias p)
             (format "~s" p)
             (format "~a" p))]
      [(ci:program-id? entity)
       (define k (ci:program-id-key entity))
       (list (path->alias k) (format "~s" k) (format "~a" k))]
      [(ci:world-id? entity)
       (list (format "~a" (ci:world-id-name entity)))]
      [(ci:image-id? entity)
       (list (format "~a" (ci:image-id-name entity)))]
      [(ci:function-id? entity)
       (define sid (ci:function-id-symbol entity))
       (define name (ci:symbol-id-defined-sym sid))
       (append
        (chain-aliases (list name))
        (let ([f (or (ci:store-get store entity 'function/final)
                     (ci:store-get store entity 'function/core))])
          (if f
              (chain-aliases (ci:label->chain (cir:core-function-label f)))
              '())))]
      [(ci:global-id? entity)
       (define sid (ci:global-id-symbol entity))
       (define name (ci:symbol-id-defined-sym sid))
       (append
        (chain-aliases (list name))
        (let ([g (ci:store-get store entity 'global/core)])
          (if g
              (chain-aliases (ci:label->chain (cir:core-global-label g)))
              '())))]
      [(ci:symbol-id? entity)
       (list (format "~a" (ci:symbol-id-defined-sym entity)))]
      [(ci:type-id? entity)
       (list (format "~a" (ci:type-id-name entity)))]
      [else '()]))
  (remove-duplicates (append base extra) equal?))

(define (resolve-entity-id session kind id-text)
  (define store (session-store session))
  (define candidates
    (remove-duplicates
     (for/list ([k (in-list (ci:store-all-keys store))]
                #:when (eq? (entity-kind-name (ci:info-key-entity k)) kind))
       (ci:info-key-entity k))
     equal?))
  (define matches
    (filter (lambda (e)
              (member id-text (entity-aliases store e)))
            candidates))
  (cond
    [(= (length matches) 1) (car matches)]
    [(> (length matches) 1)
     ;; Prefer exact display/short alias match deterministically.
     (define exact
       (filter (lambda (e)
                 (equal? id-text
                         (format "~a" (ci:entity-id->datum e))))
               matches))
     (if (pair? exact) (car exact) (car matches))]
    [else
     (error 'resolve-entity-id
            "no ~a entity matching ~s" kind id-text)]))

(define (render-print-spec session spec)
  (match-define (list kind id facet view-id) (parse-print-spec spec))
  (define store (session-store session))
  (define entity (resolve-entity-id session kind id))
  (cond
    [facet
     (unless (ci:store-has? store entity facet)
       (error 'render-print-spec
              "entity ~a has no facet ~a" id facet))
     (list (render-entity-facet session entity facet view-id))]
    [else
     (define facets
       (sort
        (remove-duplicates
         (for/list ([k (in-list (ci:store-all-keys store))]
                    #:when (equal? (ci:info-key-entity k) entity))
           (ci:info-key-facet k))
         eq?)
        string<?
        #:key symbol->string))
     (for/list ([f (in-list facets)])
       (render-entity-facet session entity f view-id))]))

(define (print-print-spec session spec
                          [out (current-output-port)])
  (for ([datum (in-list (render-print-spec session spec))])
    (write-datum-line out datum))
  (void))
