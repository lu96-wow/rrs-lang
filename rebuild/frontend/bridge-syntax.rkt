#lang racket/base

;; Bridge between the legacy syntax objects used inside the compat/ reader and
;; macro engines and the rebuild core syntax-tree/syntax-node records.
;;
;; Legacy syntax objects are only accepted/produced at translator boundaries.
;; Store facet values always contain core records (scope-set, srcloc, etc.).

(provide
 ;; syntax tree conversion
 legacy-stx->syntax-tree
 legacy-stx->syntax-node!
 syntax-tree-node->legacy-stx
 syntax-tree->legacy-stx
 legacy-module-stx->expanded-module
 ;; scope sets
 legacy-scope-set->scope-set
 scope-set->legacy-scope-set
 ;; srcloc / source-id helpers
 current-legacy-source-id-resolver
 legacy-source->source-id
 legacy-srcloc->srcloc
 srcloc->legacy-srcloc
 ;; diagnostic conversion helpers
 legacy-diagnostic->new-diagnostic
 legacy-exn->new-diagnostics)

(require racket/list
         racket/path
         racket/string
         "../core/info/api.rkt"
         "../core/syntax.rkt"
         "../core/module.rkt"
         (prefix-in c: "../compat/compiler/common/api.rkt")
         (prefix-in cms: "../compat/compiler/common/module-spec.rkt")
         (prefix-in cd: "../compat/compiler/common/diagnostic.rkt")
         (prefix-in ce: "../compat/compiler/common/error.rkt")
         (prefix-in cmodel: "../compat/compiler/macro/model.rkt"))

;; ---------------------------------------------------------------------------
;; source ids / srcloc

(define current-legacy-source-id-resolver (make-parameter #f))

(define (legacy-source->source-id src)
  (cond
    [(source-id? src) src]
    [(or (string? src) (path? src)) (path-source-id src)]
    [(symbol? src) (virtual-source-id (symbol->string src))]
    [else (virtual-source-id (format "~a" src))]))

(define (resolve-legacy-source src [resolver #f])
  (define r (or resolver (current-legacy-source-id-resolver)))
  (or (and r (r src))
      (legacy-source->source-id src)))

(define (legacy-srcloc->srcloc* loc resolver)
  (cond
    [(not loc) #f]
    [(srcloc? loc) loc]
    [(c:srcloc? loc)
     (define sid (resolve-legacy-source (c:srcloc-source loc) resolver))
     (srcloc sid (c:srcloc-start loc) (c:srcloc-end loc))]
    [(and (pair? loc) (eq? (car loc) 'src) (= 4 (length loc)))
     (define sid (resolve-legacy-source (cadr loc) resolver))
     (srcloc sid (caddr loc) (cadddr loc))]
    [else #f]))

(define (legacy-srcloc->srcloc loc)
  (legacy-srcloc->srcloc* loc #f))

(define (srcloc->legacy-srcloc loc)
  (cond
    [(not loc) #f]
    [(c:srcloc? loc) loc]
    [(srcloc? loc)
     (c:srcloc (source-id->display (srcloc-source-id loc))
               (srcloc-start loc)
               (srcloc-end loc))]
    [else #f]))

;; ---------------------------------------------------------------------------
;; scope sets

(define (legacy-scope-set->scope-set legacy)
  (cond
    [(scope-set? legacy) legacy]
    [(c:scope-set? legacy)
     (make-scope-set
      (for/list ([sc (in-list (c:scope-set-scopes legacy))])
        (scope (c:scope-id sc)
               (c:scope-key sc)
               (c:scope-kind sc)
               (c:scope-interned? sc))))]
    [else empty-scope-set]))

(define (scope-set->legacy-scope-set new)
  (cond
    [(c:scope-set? new) new]
    [(scope-set? new)
     (c:scope-set
      (for/list ([sc (in-list (scope-set-scopes new))])
        (c:scope (scope-id sc)
                 (scope-key sc)
                 (scope-kind sc)
                 (scope-interned? sc)))
      (scope-set-ids new)
      (scope-set-count new)
      (scope-set-code new))]
    [else c:empty-scope-set]))

;; ---------------------------------------------------------------------------
;; legacy syntax inspection helpers

(define (legacy-form-head-symbol s)
  (and (c:stx? s)
       (let ([els (c:syntax-list-elements s)])
         (and els
              (pair? els)
              (c:identifier? (car els))
              (c:stx-e (car els))))))

(define (safe-require-paths s)
  (with-handlers ([exn:fail? (lambda (_e) '())])
    (define els (c:syntax-list-elements s))
    (if (not els)
        '()
        (remove-duplicates
         (append*
          (for/list ([spec-syn (in-list (cdr els))])
            (define spec (cms:parse-require-spec (c:stx->datum spec-syn)))
            (cms:require-spec-paths spec)))))))

(define (provide-spec-paths spec)
  (cond
    [(cms:provide-all-from? spec) (cms:provide-all-from-paths spec)]
    [(cms:provide-rename? spec)
     (append*
      (for/list ([pr (in-list (cms:provide-rename-pairs spec))])
        (provide-spec-paths (car pr))))]
    [(cms:provide-prefix? spec)
     (append* (map provide-spec-paths (cms:provide-prefix-specs spec)))]
    [(cms:provide-except? spec)
     (provide-spec-paths (cms:provide-except-inner spec))]
    [(cms:provide-for-phase? spec)
     (append*
      (map provide-spec-paths (cms:provide-for-phase-specs spec)))]
    [else '()]))

(define (safe-provide-paths s)
  (with-handlers ([exn:fail? (lambda (_e) '())])
    (define specs (cms:parse-provide-form s))
    (remove-duplicates (append* (map provide-spec-paths specs)))))

(define (literal-payload head s)
  (define els (c:syntax-list-elements s))
  (define args (and els (cdr els)))
  (define (byte-args)
    (define vs (for/list ([a (in-list args)]) (c:stx-e a)))
    (if (andmap (lambda (v) (and (exact-integer? v) (<= 0 v 255))) vs)
        (list->bytes vs)
        #f))
  (case head
    [(#%utf8)
     (values 'char (and (pair? args) (c:stx-e (car args))))]
    [(#%string) (values 'string (byte-args))]
    [(#%bytes) (values 'bytes (byte-args))]
    [(#%vector) (values 'vector (if args (length args) 0))]
    [else (values #f #f)]))

(define (collect-legacy-list-elements s)
  ;; Collapse the legacy stx spine into elements plus an optional improper tail.
  (let loop ([cur s] [acc '()])
    (cond
      [(c:syntax-end? cur) (values (reverse acc) #f)]
      [(and (c:stx? cur) (pair? (c:stx-e cur)))
       (loop (cdr (c:stx-e cur)) (cons (car (c:stx-e cur)) acc))]
      [(c:stx? cur) (values (reverse acc) cur)]
      [else (values (reverse acc) #f)])))

(define (legacy-props->core-props p)
  (cond
    [(list? p) p]
    [(hash? p)
     (sort (for/list ([(k v) (in-hash p)]) (cons k v))
           string<?
           #:key (lambda (kv) (format "~s" (car kv))))]
    [else '()]))

(define (legacy-stx-origin legacy loc props)
  (and loc
       (if (assq 'origin props)
           (synthetic-origin loc #f 'macro)
           (source-origin loc))))

(define (cache-scopes scopes-cache legacy-scopes)
  (define converted (lambda () (legacy-scope-set->scope-set legacy-scopes)))
  (if (hash? scopes-cache)
      (hash-ref! scopes-cache legacy-scopes converted)
      (converted)))

;; ---------------------------------------------------------------------------
;; legacy syntax -> core syntax tree

(define (legacy-stx->syntax-node! builder legacy-stx [scopes-cache #f])
  (unless (c:stx? legacy-stx)
    (error 'legacy-stx->syntax-node! "expected legacy stx, got ~s" legacy-stx))
  (define e (c:stx-e legacy-stx))
  (define lscopes (c:stx-scopes legacy-stx))
  (define lloc (c:stx-srcloc legacy-stx))
  (define lprops (legacy-props->core-props (c:stx-props legacy-stx)))
  (define scopes (cache-scopes scopes-cache lscopes))
  (define loc (legacy-srcloc->srcloc lloc))
  (define origin (legacy-stx-origin legacy-stx loc lprops))

  (cond
    [(or (pair? e) (c:syntax-end? legacy-stx))
     (define-values (elem-stxs tail-stx) (collect-legacy-list-elements legacy-stx))
     (define child-ids
       (for/list ([elem (in-list elem-stxs)])
         (legacy-stx->syntax-node! builder elem scopes-cache)))
     (define tail-id
       (and tail-stx
            (c:stx? tail-stx)
            (legacy-stx->syntax-node! builder tail-stx scopes-cache)))
     (define head (legacy-form-head-symbol legacy-stx))
     (define-values (kind payload)
       (cond
         [(and (eq? head 'module)
               (>= (length elem-stxs) 3))
          (define path-stx (cadr elem-stxs))
          (define lang-stx (caddr elem-stxs))
          (define path (c:stx->datum path-stx))
          (define lang (and (c:stx? lang-stx) (c:stx-e lang-stx)))
          (values 'module-form
                  (make-module-form-syntax path lang #t #f))]
         [(memq head '(require provide))
          (define paths
            (if (eq? head 'require)
                (safe-require-paths legacy-stx)
                (safe-provide-paths legacy-stx)))
          (values 'protocol-form
                  (make-protocol-form-syntax head head paths))]
         [(memq head '(#%utf8 #%string #%bytes #%vector))
          (define-values (lit-kind lit-payload) (literal-payload head legacy-stx))
          (values 'literal-form
                  (make-literal-syntax lit-kind lit-payload))]
         [else
          (values 'list (make-list-syntax))]))
     (syntax-tree-add! builder kind loc origin lprops scopes payload
                       child-ids tail-id)]
    [(vector? e)
     (define child-ids
       (for/list ([elem (in-vector e)])
         (if (c:stx? elem)
             (legacy-stx->syntax-node! builder elem scopes-cache)
             (legacy-stx->syntax-node!
              builder (c:datum->syntax #f elem) scopes-cache))))
     (syntax-tree-add! builder 'literal-form loc origin lprops scopes
                       (make-literal-syntax 'host-vector #f)
                       child-ids #f)]
    [else
     (syntax-tree-add! builder 'atom loc origin lprops scopes
                       (make-atom-syntax e)
                       '() #f)]))

(define (legacy-stx->syntax-tree tree-id legacy-stx-list)
  (define forms
    (cond
      [(c:stx? legacy-stx-list) (list legacy-stx-list)]
      [(list? legacy-stx-list) legacy-stx-list]
      [else '()]))
  (define builder (make-syntax-tree-builder tree-id))
  (define scopes-cache (make-hash))
  (define root-ids
    (for/list ([s (in-list forms)])
      (legacy-stx->syntax-node! builder s scopes-cache)))
  (syntax-tree-finish builder root-ids))

;; ---------------------------------------------------------------------------
;; core syntax tree -> legacy syntax

(define (build-legacy-list tree node lscopes lloc lprops cache)
  (define elems
    (for/list ([cid (in-list (or (syntax-node-child-ids node) '()))])
      (syntax-tree-node->legacy-stx* tree cid cache)))
  (define tail
    (if (syntax-node-tail-id node)
        (syntax-tree-node->legacy-stx* tree (syntax-node-tail-id node) cache)
        (c:make-syntax-nil lscopes lloc lprops)))
  (for/fold ([out tail]) ([x (in-list (reverse elems))])
    (c:stx (cons x out) lscopes lloc lprops)))

(define (syntax-tree-node->legacy-stx* tree node-id cache)
  (cond
    [(hash-has-key? cache node-id) (hash-ref cache node-id)]
    [else
     (define node (syntax-tree-ref tree node-id))
     (define lscopes (scope-set->legacy-scope-set (syntax-node-scopes node)))
     (define lloc (srcloc->legacy-srcloc (syntax-node-srcloc node)))
     (define props
       (let ([p (syntax-node-props node)])
         (if (list? p) p '())))
     (define kind (syntax-node-kind node))
     (define payload (syntax-node-payload node))
     (define out
       (cond
         [(eq? kind 'atom)
          (c:stx (atom-syntax-value payload) lscopes lloc props)]
         [(and (eq? kind 'literal-form)
               (literal-syntax? payload)
               (eq? (literal-syntax-kind payload) 'host-vector))
          (let ([elems
                 (for/list ([cid (in-list (or (syntax-node-child-ids node) '()))])
                   (syntax-tree-node->legacy-stx* tree cid cache))])
            (c:stx (for/vector ([x (in-list elems)]) x) lscopes lloc props))]
         [else
          (build-legacy-list tree node lscopes lloc props cache)]))
     (hash-set! cache node-id out)
     out]))

(define (syntax-tree-node->legacy-stx tree node-id [cache #f])
  (define c* (or cache (make-hash)))
  (syntax-tree-node->legacy-stx* tree node-id c*))

(define (syntax-tree->legacy-stx tree [form-ids #f])
  (define cache (make-hash))
  (define ids (or form-ids (syntax-tree-root-ids tree)))
  (for/list ([id (in-list ids)])
    (syntax-tree-node->legacy-stx* tree id cache)))

;; ---------------------------------------------------------------------------
;; legacy module -> expanded-module

(define (legacy-module-stx->expanded-module module-id legacy-module
                                            #:generation [generation 1])
  (define forms
    (cond
      [(cmodel:macro-module? legacy-module)
       (cmodel:macro-module-syntax legacy-module)]
      [(c:stx? legacy-module)
       (define els (c:syntax-list-elements legacy-module))
       (cond
         [(and els
               (>= (length els) 4)
               (eq? (c:stx-e (car els)) 'module))
          (drop els 3)]
         [else (list legacy-module)])]
      [(list? legacy-module) legacy-module]
      [else '()]))
  (define tree-id (make-syntax-tree-id module-id generation))
  (define tree (legacy-stx->syntax-tree tree-id forms))
  (make-expanded-module module-id (syntax-tree-root-ids tree) tree))

;; ---------------------------------------------------------------------------
;; compat diagnostics -> core diagnostics

(define (legacy-diagnostic->new-diagnostic d
                                           #:owner [owner 'frontend]
                                           #:resolver [resolver #f])
  (define legacy-loc (cd:diagnostic-srcloc d))
  (define loc
    (if resolver
        (parameterize ([current-legacy-source-id-resolver resolver])
          (legacy-srcloc->srcloc legacy-loc))
        (legacy-srcloc->srcloc legacy-loc)))
  (define who (cd:diagnostic-who d))
  (define legacy-kind (cd:diagnostic-kind d))
  (define inferred (cd:infer-error-kind who))
  (define code
    (if (symbol? inferred)
        inferred
        (if (symbol? legacy-kind) legacy-kind 'internal)))
  (define kind
    (if (symbol? legacy-kind)
        legacy-kind
        (if (symbol? inferred) inferred 'internal)))
  (make-diagnostic kind
                   'error
                   owner
                   loc
                   (and loc (source-origin loc))
                   code
                   (cd:diagnostic-msg d)
                   (list (cons 'who who)
                         (cons 'form (cd:diagnostic-form d)))
                   #f))

(define (legacy-exn->new-diagnostics e
                                     #:owner [owner 'frontend]
                                     #:resolver [resolver #f])
  (for/list ([d (in-list (ce:exn->diagnostics e))])
    (legacy-diagnostic->new-diagnostic d #:owner owner #:resolver resolver)))
