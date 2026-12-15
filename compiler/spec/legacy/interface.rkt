#lang racket/base

;; Module interface data and the import/export passes.
;;
;; `resolve-imports` and `resolve-provides` are pure functions over explicit
;; binding events.  `#:spaces` says which namespaces the pass owns; the front
;; end owns macro only and leaves value/type/label to language consumers.

(provide (struct-out require-req)
         (struct-out provide-req)
         (struct-out export-event)
         (struct-out module-interface)
         require-spec->datum
         provide-spec->datum
         require-req->datum
         provide-req->datum
         export-event->datum
         module-interface->datum
         resolve-imports
         resolve-provides
         assemble-interface)

(require racket/list
         racket/match
         "../../common/api.rkt"
         "spec.rkt"
         "binding.rkt"
         "../../common/diagnostic.rkt")


;; One parsed require spec.  `spaces`/`paths` are cached views of `spec`.
(struct require-req (spec paths spaces phase origin replace? form-index) #:transparent)
;; spec       : require-spec (spec/legacy/spec.rkt)
;; phase      : exact-nonnegative-integer      ; 0 today; 1 for (for-syntax ...)
;; origin     : 'source | 'macro
;; replace?  : boolean


;; One (provide ...) form's parsed specs.  `phase` is the phase of the
;; provided names: 0 for a plain provide, 1 for (provide (for-syntax ...)).
(struct provide-req (phase specs origin replace? form-index) #:transparent)


(struct export-event (name space hname phase kind type origin) #:transparent)
;; kind  : 'variable | 'procedure | 'type | 'macro | 'unknown
;; type  : any (a declaration payload; 'unknown until the consumer fills it)

(struct module-interface (path lang exports imports) #:transparent)

;; ---------------------------------------------------------------------------
;; datum views

(define (require-spec->datum s)
  (cond
    [(req-path? s) (req-path-path s)]
    [(req-rename? s)
     (cons 'rename-in
           (cons (req-rename-path s)
                 (for/list ([pr (in-list (req-rename-pairs s))])
                   (list (car pr) (cdr pr)))))]
    [(req-prefix? s) (list 'prefix-in (req-prefix-prefix s) (require-spec->datum (req-prefix-inner s)))]
    [(req-only? s) (cons 'only-in (cons (req-only-path s) (req-only-names s)))]
    [(req-except? s) (cons 'except-in (cons (req-except-path s) (req-except-names s)))]
    [else s]))

(define (provide-spec->datum s)
  (cond
    [(provide-name? s)
     (define id (provide-name-id s))
     (define name (if (identifier? id) (stx->datum id) id))
     (define space (provide-name-space s))
     (if space (list space name) name)]
    [(provide-all-defined? s) '(all-defined-out)]
    [(provide-all-from? s) (cons 'all-from-out (provide-all-from-paths s))]
    [(provide-rename? s)
     (cons 'rename-out
           (for/list ([pr (in-list (provide-rename-pairs s))])
             (list (provide-spec->datum (car pr)) (stx-e (cadr pr)))))]
    [(provide-prefix? s)
     (cons 'prefix-out
           (cons (provide-prefix-prefix s)
                 (map provide-spec->datum (provide-prefix-specs s))))]
    [(provide-except? s)
     (cons 'except-out
           (cons (provide-spec->datum (provide-except-inner s))
                 (provide-except-names s)))]
    [else s]))

(define (require-req->datum r)
  (list 'require-req
        (require-spec->datum (require-req-spec r))
        (require-req-paths r)
        (require-req-spaces r)
        (require-req-phase r)
        (require-req-origin r)
        (require-req-replace? r)
        (require-req-form-index r)))

(define (provide-req->datum r)
  (list 'provide-req
        (provide-req-phase r)
        (map provide-spec->datum (provide-req-specs r))
        (provide-req-origin r)
        (provide-req-replace? r)
        (provide-req-form-index r)))

(define (export-event->datum e)
  (list 'export
        (export-event-name e)
        (export-event-space e)
        (hname->datum (export-event-hname e))
        (export-event-phase e)
        (export-event-kind e)
        (export-event-type e)
        (export-event-origin e)))

(define (module-interface->datum i)
  (list 'interface
        (module-interface-path i)
        (module-interface-lang i)
        (map export-event->datum (module-interface-exports i))
        (map binding-event->datum (module-interface-imports i))))

;; ---------------------------------------------------------------------------
;; imports

;; This is MO6 "未匹配到导出的 name-spec ⇒ 错误", made explicit.
(define (unmatched-require-names spec entries spaces)
  (define (owned? space) (memq space spaces))
  (define all-spaces-known?
    (andmap (lambda (s) (memq s spaces)) '(value type macro label)))
  (define (exported? name space)
    (for/or ([e (in-list entries)])
      (and (eq? (car e) name)
           (or (not space) (eq? (cadr e) space)))))
  (let loop ([s spec])
    (match s
      [(req-path _) '()]
      ;; A bare name has no explicit space.  A full pass (all spaces known)
      ;; can validate it; a partial macro-only pass must leave it for the
      ;; value/type consumer.
      [(req-rename _ pairs)
       (if all-spaces-known?
           (for/list ([pr (in-list pairs)]
                      #:unless (exported? (car pr) #f))
             (car pr))
           '())]
      [(req-prefix _ inner) (loop inner)]
      [(req-only _ names)
       (for/list ([n (in-list names)]
                  #:when (let ([sp (name-spec-space n)])
                           (or (and sp (owned? sp)) (and (not sp) all-spaces-known?)))
                  #:unless (exported? (name-spec-name n) (name-spec-space n)))
         (name-spec-name n))]
      [(req-except _ names)
       (if all-spaces-known?
           (for/list ([n (in-list names)]
                      #:unless (exported? (name-spec-name n) (name-spec-space n)))
             (name-spec-name n))
           '())])))

;; resolve-imports :
;;   reqs x interface-db x defs x importer-scope-ids x initial-env
;;   [#:spaces spaces]
;;   -> (values imports effective-defs diagnostics)
;;
;; `spaces` says which namespaces THIS pass owns.  The front end owns macro
;; only; value/type/label imports are deferred to language consumers.  Only
;; explicit name specs in owned spaces are validated here.
;;
;; `effective-defs` is defs minus any definition superseded by an
;; (replace (require ...)).  It is returned rather than mutated.
(define (resolve-imports reqs ifaces defs importer-scope-ids initial-env
                         #:spaces [spaces '(value type macro label)])
  (define (owned? space) (memq space spaces))
  (define (same-key? a-name a-space b-name b-space)
    (and (eq? a-name b-name) (eq? a-space b-space)))

  (define (add-import events defs diags be replace?)
    (define local (binding-event-name be))
    (define space (binding-event-space be))
    (define import-conflict
      (findf (lambda (x) (same-key? (binding-event-name x) (binding-event-space x) local space))
             events))
    (define def-conflict
      (findf (lambda (d) (same-key? (binding-event-name d) (binding-event-space d) local space))
             defs))
    (cond
      [(and import-conflict
            (hname=? (binding-event-hname import-conflict) (binding-event-hname be)))
       (values events defs diags)]
      [import-conflict
       (if replace?
           (values (append (filter (lambda (x) (not (eq? x import-conflict))) events)
                           (list be))
                   defs diags)
           (values events defs
                   (append diags
                           (list (make-diagnostic
                                  'require
                                  (format "conflicting imports for ~a (~a space)" local space)
                                  (binding-event->datum be))))))]
      [def-conflict
       (if replace?
           (values (append events (list be))
                   (filter (lambda (d) (not (eq? d def-conflict))) defs)
                   diags)
           (values events defs
                   (append diags
                           (list (make-diagnostic
                                  'require
                                  (format "import for ~a (~a space) conflicts with a local definition"
                                          local space)
                                  (binding-event->datum be))))))]
      [else (values (append events (list be)) defs diags)]))

  (for/fold ([imports '()] [defs defs] [diags '()]) ([r (in-list reqs)])
    (define phase (require-req-phase r))
    (for/fold ([imports imports] [defs defs] [diags diags])
              ([path (in-list (require-req-paths r))])
      (define iface (hash-ref ifaces path #f))
      (cond
        [(not iface)
         (values imports defs
                 (append diags
                         (list (make-diagnostic 'require
                                                (format "unknown module path: ~a" path)
                                                (require-req->datum r)))))]
        [else
         (define entries
           (for/list ([e (in-list (module-interface-exports iface))]
                      #:when (owned? (export-event-space e)))
             (list (export-event-name e) (export-event-space e) e)))
         (define missing (unmatched-require-names (require-req-spec r) entries spaces))
         (define missing-diags
           (for/list ([n (in-list missing)])
             (make-diagnostic 'require
                              (format "no such export: ~a" n)
                              (require-req->datum r))))
         (define resolved (resolve-require-exports (require-req-spec r) entries))
         (define phase-mismatch
           (for/list ([x (in-list resolved)]
                      #:unless (eq? (export-event-phase (caddr x)) phase))
             (make-diagnostic 'require
                              (format "phase mismatch for ~a" (car x))
                              (require-req->datum r))))
         (define kept
           (filter (lambda (x) (and (owned? (cadr x))
                                    (eq? (export-event-phase (caddr x)) phase)))
                   resolved))
         (for/fold ([imports imports] [defs defs]
                    [diags (append diags missing-diags phase-mismatch)])
                   ([x (in-list kept)])
           (match-define (list local space ev) x)
           (define be (binding-event phase space (export-event-hname ev) local
                                     importer-scope-ids
                                     (require-req-form-index r)
                                     'imported path))
           (add-import imports defs diags be (require-req-replace? r)))]))))

;; ---------------------------------------------------------------------------
;; exports

;; resolve-provides :
;;   reqs x defs x imports x initial-env [declarations] [#:spaces spaces]
;;   -> (values exports diagnostics)
;;
;; `spaces` says which namespaces THIS pass owns.  The front end owns macro
;; only; value/type/label are assembled by language consumers later.  In a
;; partial pass:
;;   - explicit specs in unowned spaces are skipped (deferred);
;;   - a bare id with no owned hit is skipped (an unowned space may have it);
;;   - all-defined-out / all-from-out export only owned spaces.
;; With the default (all spaces) the pass is complete and reports undefined
;; exports.
;;
;; `declarations : hash[hname -> declaration]` is the language consumer's
;; explicit contribution.  Missing entries stay 'unknown; nothing else changes.
(define (resolve-provides reqs defs imports initial-env [declarations (hash)]
                          #:spaces [spaces '(value type macro label)])
  (define all-spaces '(value type macro label))
  (define (owned? space) (memq space spaces))
  (define all-owned? (andmap (lambda (s) (memq s spaces)) all-spaces))
  (define all-bindings (append defs imports))

  (define (lookup-id id space phase)
    (lookup-binding id all-bindings phase space))

  (define (declaration-of be)
    (hash-ref declarations (binding-event-hname be) #f))

  (define (bind->export name be)
    (define d (declaration-of be))
    (export-event name
                  (binding-event-space be)
                  (binding-event-hname be)
                  (binding-event-phase be)
                  (if d (declaration-kind d) 'unknown)
                  (if d (declaration-type d) 'unknown)
                  (if (eq? (binding-event-origin be) 'imported) 'imported 'defined)))

  ;; Preclude a misleading "undefined export" for a name that exists in the
  ;; initial env at some phase.  The diagnostic still says it is not a module
  ;; export (MO4).
  (define (prelude-hit name wanted-space)
    (for*/or ([space (in-list (if wanted-space (list wanted-space) '(value type macro)))]
              [phase (in-list '(0 1))])
      (define ib (initial-env-ref initial-env phase space name))
      (and ib (cons space (initial-binding-origin ib)))))

  (define (undefined-exports name wanted-space spec-datum)
    (define hit (prelude-hit name wanted-space))
    (define msg
      (cond
        [hit (format "~a is a ~a binding; prelude/core names are not module exports (MO4)"
                     name (cdr hit))]
        [else (format "undefined export: ~a" name)]))
    (values '() (list (make-diagnostic 'provide msg spec-datum))))

  (define (materialize spec phase)
    (cond
      [(provide-name? spec)
       (define id (provide-name-id spec))
       (define wanted (provide-name-space spec))
       (cond
         [(not (identifier? id))
          (values '() (list (make-diagnostic 'provide
                                             (format "bad provide name: ~a" id)
                                             (provide-spec->datum spec))))]
         [wanted
          (cond
            [(not (owned? wanted))
             ;; this pass does not own the space; a later stage resolves it
             (values '() '())]
            [else
             (define name (stx-e id))
             (define-values (be why) (lookup-id id wanted phase))
             (cond
               [(eq? why 'ambiguous)
                (values '() (list (make-diagnostic 'provide
                                                   (format "ambiguous export: ~a" name)
                                                   (provide-spec->datum spec))))]
               [be (values (list (bind->export name be)) '())]
               [else (undefined-exports name wanted (provide-spec->datum spec))])])]
         [else
          (define name (stx-e id))
          (define hits
            (for/fold ([acc '()]) ([space (in-list all-spaces)])
              (define-values (be _why) (lookup-id id space phase))
              (if (and be (owned? space)) (cons be acc) acc)))
          (cond
            [(null? hits)
             (if all-owned?
                 (undefined-exports name #f (provide-spec->datum spec))
                 ;; an unowned space may have this name; defer
                 (values '() '()))]
            [else (values (for/list ([be (in-list (reverse hits))])
                            (bind->export name be))
                          '())])])]

      [(provide-all-defined? spec)
       ;; "当前 module 自己定义的所有绑定（不含 import），所有空间" (12 §5.2).
       ;; Only phase-0 bindings are exportable by a plain provide.
       (values (for/list ([be (in-list defs)]
                          #:when (and (owned? (binding-event-space be))
                                      (= phase (binding-event-phase be))))
                 (bind->export (binding-event-name be) be))
               '())]

      [(provide-all-from? spec)
       (define wanted (provide-all-from-paths spec))
       (define (wanted-source? source)
         (or (null? wanted) (ormap (lambda (p) (equal? p source)) wanted)))
       (values (for/list ([be (in-list imports)]
                          #:when (and (eq? (binding-event-origin be) 'imported)
                                      (owned? (binding-event-space be))
                                      (= phase (binding-event-phase be))
                                      (wanted-source? (binding-event-source-path be))))
                 (bind->export (binding-event-name be) be))
               '())]

      [(provide-rename? spec)
       (for/fold ([exports '()] [diags '()])
                 ([pr (in-list (provide-rename-pairs spec))])
         (define-values (es ds) (materialize (car pr) phase))
         (define new-name (stx-e (cadr pr)))
         (values (append exports
                         (for/list ([e (in-list es)])
                           (struct-copy export-event e [name new-name])))
                 (append diags ds)))]

      [(provide-prefix? spec)
       (for/fold ([exports '()] [diags '()])
                 ([sub (in-list (provide-prefix-specs spec))])
         (define-values (es ds) (materialize sub phase))
         (values (append exports
                         (for/list ([e (in-list es)])
                           (struct-copy export-event e
                                        [name (string->symbol
                                               (format "~a~a"
                                                       (provide-prefix-prefix spec)
                                                       (export-event-name e)))])))
                 (append diags ds)))]

      [(provide-except? spec)
       (define-values (es ds) (materialize (provide-except-inner spec) phase))
       (define drop (provide-except-names spec))
       (values (for/list ([e (in-list es)]
                          #:unless (memq (export-event-name e) drop))
                 e)
               ds)]

      [else (values '() (list (make-diagnostic 'provide "bad provide spec" spec)))]))

  (define (put-export exports diags e replace?)
    (define conflict
      (findf (lambda (x) (and (eq? (export-event-name x) (export-event-name e))
                              (eq? (export-event-space x) (export-event-space e))))
             exports))
    (cond
      [(not conflict) (values (append exports (list e)) diags)]
      [(hname=? (export-event-hname conflict) (export-event-hname e))
       ;; same identity: duplicate export merges (12 §5.2)
       (values exports diags)]
      [replace?
       (values (append (filter (lambda (x) (not (eq? x conflict))) exports) (list e))
               diags)]
      [else
       (values exports
               (append diags
                       (list (make-diagnostic
                              'provide
                              (format "conflicting exports for ~a (~a space)"
                                      (export-event-name e) (export-event-space e))
                              (export-event->datum e)))))]))

  (for/fold ([exports '()] [diags '()]) ([r (in-list reqs)])
    (for/fold ([exports exports] [diags diags]) ([spec (in-list (provide-req-specs r))])
      (define-values (es ds) (materialize spec (provide-req-phase r)))
      (for/fold ([exports exports] [diags (append diags ds)]) ([e (in-list es)])
        (put-export exports diags e (provide-req-replace? r))))))

;; ---------------------------------------------------------------------------
;; assembly

;; ---------------------------------------------------------------------------
;; assembly

(define (assemble-interface path lang exports imports)
  (module-interface path lang exports imports))
