#lang racket/base

;; Runtime (value/type) require projection from the shared module protocol.
;;
;; The macro frontend owns macro/phase projection.  The rt language core
;; projects the same require forms onto value/type declarations exported by
;; provider modules: `resolve-require-spec` already implements the shared
;; surface operators (`only-in`, `rename-in`, `prefix-in`, `except-in`, ...),
;; so this pass only maps selected provider exports to concrete declaration
;; records and import bindings.

(provide project-rt-imports)

(require racket/list
         "../../common/api.rkt"
         "../../common/module-spec.rkt"
         "../../common/diagnostic.rkt"
         "../../macro/model.rkt"
         "datum.rkt"
         "names.rkt")

;; ---------------------------------------------------------------------------
;; require forms in language-facing syntax

;; Flatten the require forms preserved in a macro-module into
;; (list (cons parsed-spec replace?)), retaining source order.  Only runtime
;; phase items are projected here; syntax/meta phases belong to the macro
;; frontend.
(define (collect-runtime-require-specs forms)
  (define out-rev '())
  (define (walk f replace?)
    (define es (and (stx? f) (syntax-list-elements f)))
    (when es
      (case (and (identifier? (car es)) (stx-e (car es)))
        [(replace)
         (when (= (length es) 2)
           (walk (cadr es) #t))]
        [(begin)
         (for ([x (in-list (cdr es))]) (walk x replace?))]
        [(require)
         (for ([spec-syn (in-list (cdr es))])
           (define spec (parse-require-spec (stx->datum spec-syn)))
           (for ([item (in-list (require-spec-items spec phase-runtime))])
             (when (phase=? (car item) phase-runtime)
               (set! out-rev
                     (cons (cons (cdr item) replace?) out-rev)))))]
        [else (void)])))
  (for ([f (in-list forms)]) (walk f #f))
  (reverse out-rev))

;; ---------------------------------------------------------------------------
;; provider declaration lookup

(define (declaration-export-entries decls)
  (for/list ([e (in-list (rt-declarations-exports decls))]
             #:when (memq (export-decl-space e) '(value type)))
    (list (export-decl-name e) (export-decl-space e) e)))

(define (find-by-key xs key accessor)
  (findf (lambda (x) (equal? (accessor x) key)) xs))

(define (find-fun decls key)
  (find-by-key (rt-declarations-funs decls) key fun-decl-key))

(define (find-boundary decls key)
  (find-by-key (rt-declarations-boundaries decls) key boundary-decl-key))

(define (find-global decls key)
  (find-by-key (rt-declarations-globals decls) key global-decl-key))

(define (find-const decls key)
  (find-by-key (rt-declarations-consts decls) key const-decl-key))

(define (find-type decls key)
  (find-by-key (rt-declarations-types decls) key type-decl-key))

(define (find-struct decls key)
  (find-by-key (rt-declarations-structs decls) key struct-decl-key))

;; ---------------------------------------------------------------------------
;; projection

;; project-rt-imports :
;;   macro-module x provider-decls-hash[path -> rt-declarations]
;;   -> (values rt-imports diagnostics)
(define (project-rt-imports macro-module provider-decls)
  (define diags-rev '())
  (define binding-order-rev '())
  (define binding-table (make-hash))       ; (space . local) -> binding entry
  (define fun-table (make-hash))
  (define boundary-table (make-hash))
  (define global-table (make-hash))
  (define const-table (make-hash))
  (define type-table (make-hash))
  (define struct-table (make-hash))

  (define (add-diag! who msg form)
    (set! diags-rev (cons (make-diagnostic who msg form) diags-rev)))

  (define (record-binding! local space key payload
                           replace? source-path export-name)
    (define k (cons space local))
    (define old (hash-ref binding-table k #f))
    (define entry (list local space key payload source-path export-name))
    (cond
      [(not old)
       (hash-set! binding-table k entry)
       (set! binding-order-rev (cons k binding-order-rev))]
      [(equal? (caddr old) key) (void)]
      [replace?
       (hash-set! binding-table k entry)]
      [else
       (add-diag! 'rt-require
                  (format "conflicting ~a imports for ~a" space local)
                  (list 'import local space key))]))

  (define (record-decl! table order-rev-box key decl)
    (unless (hash-has-key? table key)
      (hash-set! table key decl)
      (set-box! order-rev-box (cons key (unbox order-rev-box)))))

  (define fun-order-box (box '()))
  (define boundary-order-box (box '()))
  (define global-order-box (box '()))
  (define const-order-box (box '()))
  (define type-order-box (box '()))
  (define struct-order-box (box '()))

  (define (merge-structs! provider)
    (for ([sd (in-list (rt-declarations-structs provider))])
      (record-decl! struct-table struct-order-box (struct-decl-key sd) sd)))

  (define (import-export! provider local space export replace?)
    (define key (export-decl-key export))
    (define source-path (rt-declarations-path provider))
    (define export-name (export-decl-name export))
    (case space
      [(value)
       (define fd (find-fun provider key))
       (cond
         [fd
          (record-binding! local 'value key
                           (make-rt-binding 'procedure key #f)
                           replace? source-path export-name)
          (record-decl! fun-table fun-order-box key fd)
          (define bd (find-boundary provider key))
          (when bd
            (record-decl! boundary-table boundary-order-box key bd))
          (merge-structs! provider)]
         [else
          (define cd (find-const provider key))
          (cond
            [cd
             (record-binding! local 'value key
                              (make-rt-binding 'const key
                                               (const-decl-type cd))
                              replace? source-path export-name)
             (record-decl! const-table const-order-box key cd)]
            [else
             (define gd (find-global provider key))
             (cond
               [gd
                (record-binding! local 'value key
                                 (make-rt-binding 'value key
                                                  (global-decl-type gd))
                                 replace? source-path export-name)
                (record-decl! global-table global-order-box key gd)
                (merge-structs! provider)]
               [else
                (add-diag! 'rt-require
                           (format "provider ~a has no declaration for export ~a"
                                   (rt-declarations-path provider) local)
                           (list 'export local space key))])])])]
      [(type)
       (define td (find-type provider key))
       (cond
         [td
          (record-binding! local 'type key
                           (make-rt-binding 'type-ref key #f)
                           replace? source-path export-name)
          (record-decl! type-table type-order-box key td)
          (define sd (find-struct provider key))
          (when sd
            (record-decl! struct-table struct-order-box key sd))
          (merge-structs! provider)]
         [else
          (add-diag! 'rt-require
                     (format "provider ~a has no declaration for export ~a"
                             (rt-declarations-path provider) local)
                     (list 'export local space key))])]
      [else (void)]))

  (define (project-spec! spec replace? provider)
    (define entries (declaration-export-entries provider))
    (define-values (selected missing) (resolve-require-spec spec entries))
    (for ([n (in-list missing)]
          #:when (memq (name-spec-space n) '(value type)))
      (add-diag! 'rt-require
                 (format "no such ~a export: ~a"
                         (name-spec-space n) (name-spec-name n))
                 (name-spec->datum n)))
    (for ([x (in-list selected)])
      (define local (car x))
      (define space (cadr x))
      (define export (caddr x))
      (when (memq space '(value type))
        (import-export! provider local space export replace?))))

  (for ([item (in-list (collect-runtime-require-specs
                        (macro-module-syntax macro-module)))])
    (define spec (car item))
    (define replace? (cdr item))
    ;; A require spec can mention several paths only through explicit phase
    ;; wrappers, which were already flattened; iterate defensively anyway.
    (for ([path (in-list (require-spec-paths spec))])
      (define provider (hash-ref provider-decls path #f))
      ;; Requires of macro-only modules (for example the default syntax
      ;; module) have no runtime declarations; their macro part was already
      ;; checked by the macro frontend.
      (when provider
        (project-spec! spec replace? provider))))

  ;; Keep declaration order matching first import order.
  (define (ordered-decls table order-rev-box)
    (for/list ([k (in-list (reverse (unbox order-rev-box)))])
      (hash-ref table k)))
  (define funs (ordered-decls fun-table fun-order-box))
  (define boundaries (ordered-decls boundary-table boundary-order-box))
  (define globals (ordered-decls global-table global-order-box))
  (define consts (ordered-decls const-table const-order-box))
  (define types (ordered-decls type-table type-order-box))
  (define structs (ordered-decls struct-table struct-order-box))
  (define bindings
    (for/list ([k (in-list (reverse binding-order-rev))])
      (hash-ref binding-table k)))

  (values (make-rt-imports bindings funs globals types structs
                           boundaries consts)
          (reverse diags-rev)))
