#lang racket/base

;; Layer S1 scheme / mixed reader translator.
;;
;; Reads scheme and mixed rt/scheme source through the frozen compat readers,
;; bridges the legacy syntax objects to core syntax-tree/module records, writes
;; reader facets into the compile store, and keeps legacy module syntax only in
;; the session-private legacy key (list 'legacy-reader-module module-id).

(provide register-scheme-reader-facets!
         read-scheme-source!
         read-scheme-file!
         read-mixed-source!
         read-mixed-file!
         read-legacy-mixed-module-file
         default-scheme-module-paths
         default-mixed-module-paths)

(require racket/file
         racket/list
         racket/path
         "../core/info/api.rkt"
         "../core/module.rkt"
         "../core/syntax.rkt"
         "../driver/session.rkt"
         "../frontend/bridge-syntax.rkt"
         (prefix-in srviews: "frontend/views-reader.rkt")
         (prefix-in crt: "../compat/rt/compiler/common/api.rkt")
         (prefix-in cd: "../compat/compiler/common/diagnostic.rkt")
         (prefix-in ce: "../compat/compiler/common/error.rkt")
         (prefix-in crd: "../compat/rt/compiler/common/diagnostic.rkt")
         (prefix-in cre: "../compat/rt/compiler/common/error.rkt")
         (prefix-in rtp: "../compat/rt/compiler/common/protocol-path.rkt")
         (prefix-in sr: "../compat/scheme/compiler/reader.rkt")
         (prefix-in srm: "../compat/scheme/compiler/reader/module.rkt")
         (prefix-in mixed: "../compat/scheme/compiler/mixed-reader.rkt"))

;; ---------------------------------------------------------------------------
;; facet registration

(define (register-scheme-reader-facets! session)
  (srviews:register-scheme-reader-facets! session)
  (void))

;; ---------------------------------------------------------------------------
;; facet writes

(define (put-facet! session entity facet value
                    #:origin [origin #f]
                    #:deps [deps '()])
  (store-put! (session-store session)
              (info-key entity facet)
              value
              #:producer 'frontend-reader
              #:deps deps
              #:origin origin))

;; ---------------------------------------------------------------------------
;; legacy source-id mapping (shared session-private map with rt reader)

(define (legacy-source-map session)
  (session-legacy-box session 'legacy-source-id-map make-hash))

(define (remember-legacy-source! session legacy-src sid)
  (when (or (string? legacy-src) (symbol? legacy-src) (path? legacy-src))
    (hash-set! (legacy-source-map session) legacy-src sid))
  sid)

(define (session-source-resolver session)
  (define m (legacy-source-map session))
  (lambda (src)
    (hash-ref m src (lambda () (legacy-source->source-id src)))))

;; ---------------------------------------------------------------------------
;; compat diagnostics -> core diagnostics

(define (compat-exn->diagnostics e)
  (cond
    [(cre:diagnostic-exn? e) (cre:diagnostic-exn-diagnostics e)]
    [(ce:diagnostic-exn? e) (ce:diagnostic-exn-diagnostics e)]
    [else (cre:exn->diagnostics e)]))

(define (make-core-compat-diagnostic d owner
                                     get-kind get-who get-msg get-srcloc
                                     get-form infer)
  (define loc (legacy-srcloc->srcloc (get-srcloc d)))
  (define who (get-who d))
  (define legacy-kind (get-kind d))
  (define inferred (infer who))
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
                   (get-msg d)
                   (list (cons 'who who)
                         (cons 'form (get-form d)))
                   #f))

(define (compat-diagnostic->core-diagnostic d owner)
  (cond
    [(crd:diagnostic? d)
     (make-core-compat-diagnostic
      d owner
      crd:diagnostic-kind crd:diagnostic-who crd:diagnostic-msg
      crd:diagnostic-srcloc crd:diagnostic-form crd:infer-error-kind)]
    [(cd:diagnostic? d)
     (make-core-compat-diagnostic
      d owner
      cd:diagnostic-kind cd:diagnostic-who cd:diagnostic-msg
      cd:diagnostic-srcloc cd:diagnostic-form cd:infer-error-kind)]
    [else
     (make-diagnostic 'internal 'error owner #f #f 'internal
                      "unknown compat diagnostic" '() #f)]))

(define (commit-compat-exn! session e owner)
  (define store (session-store session))
  (define resolver (session-source-resolver session))
  (parameterize ([current-legacy-source-id-resolver resolver])
    (for ([d (in-list (compat-exn->diagnostics e))])
      (store-add-diagnostic!
       store
       (compat-diagnostic->core-diagnostic d owner)))))

;; ---------------------------------------------------------------------------
;; source units

(define (read-file-text/maybe path)
  (with-handlers ([exn:fail? (lambda (_e) #f)])
    (and (file-exists? path) (file->string path))))

(define (abs-file-path p)
  (simplify-path
   (path->complete-path (if (path? p) p (string->path p)))
   #f))

(define (source-unit-legacy-name su)
  (let ([v (source-id-value (source-unit-id su))])
    (if (path? v) (path->string v) v)))

(define (ensure-source-unit-file! session abs-path lang)
  (define abs (abs-file-path abs-path))
  (define sid (path-source-id abs))
  (define existing (store-get (session-store session) sid 'source/unit))
  (cond
    [existing
     (when (and lang
                (not (eq? lang 'unknown))
                (eq? (source-unit-language existing) 'unknown))
       (define su (struct-copy source-unit existing [language lang]))
       (put-facet! session sid 'source/unit su
                   #:origin (source-origin
                             (srcloc sid 0
                                     (string-length
                                      (source-unit-text su))))))]
    [else
     (define text (read-file-text/maybe abs))
     (when text
       (define su (make-source-unit sid (or lang 'unknown)
                                    text (path->string abs)))
       (put-facet! session sid 'source/unit su
                   #:origin (source-origin
                             (srcloc sid 0 (string-length text)))))])
  (remember-legacy-source! session (path->string abs) sid)
  sid)

(define (path-source-id->file src)
  (define v (if (source-id? src) (source-id-value src) src))
  (define p
    (cond
      [(path? v) (simplify-path (path->complete-path v) #f)]
      [(and (string? v) (absolute-path? (string->path v)))
       (simplify-path (string->path v) #f)]
      [else #f]))
  (and p (file-exists? p) p))

;; ---------------------------------------------------------------------------
;; module syntax helpers

(define (legacy-module-id module-stx)
  (and (crt:stx? module-stx)
       (let ([els (crt:syntax-list-elements module-stx)])
         (and els
              (>= (length els) 3)
              (crt:identifier? (car els))
              (eq? (crt:stx-e (car els)) 'module)
              (let* ([path (crt:stx->datum (cadr els))]
                     [lang (crt:stx-e (caddr els))])
                (and (crt:module-path? path)
                     (symbol? lang)
                     (module-id path lang)))))))

(define (module-body-forms module-stx)
  (define els (crt:syntax-list-elements module-stx))
  (if (and els (>= (length els) 3))
      (drop els 3)
      '()))

(define (collect-protocol-forms tree)
  (define rev '())
  (define (walk id)
    (define node (syntax-tree-ref tree id))
    (when (eq? (syntax-node-kind node) 'protocol-form)
      (define p (syntax-node-payload node))
      (when (protocol-form-syntax? p)
        (set! rev
              (cons (make-protocol-form
                     (protocol-form-syntax-kind p)
                     id
                     (syntax-node-srcloc node)
                     (protocol-form-syntax-raw-head p)
                     (protocol-form-syntax-resolved-paths p))
                    rev))))
    (for ([cid (in-list (or (syntax-node-child-ids node) '()))])
      (walk cid))
    (when (syntax-node-tail-id node)
      (walk (syntax-node-tail-id node))))
  (for ([rid (in-list (syntax-tree-root-ids tree))])
    (walk rid))
  (reverse rev))

(define (protocol-form-deps pfs)
  (remove-duplicates
   (append*
    (for/list ([pf (in-list pfs)]
               #:when (eq? (protocol-form-kind pf) 'require))
      (protocol-form-resolved-paths pf)))))

(define (register-reader-module! session module-stx entry-id)
  (define mid (legacy-module-id module-stx))
  (and mid
       (let* ([resolver (session-source-resolver session)]
              [store (session-store session)]
              [lang (module-id-lang mid)])
         (parameterize ([current-legacy-source-id-resolver resolver])
           (define lheader (crt:stx-srcloc module-stx))
           (define header-loc (legacy-srcloc->srcloc lheader))
           (define header-src-id
             (and header-loc (srcloc-source-id header-loc)))
           ;; Remember/map the legacy source name and ensure a source/unit
           ;; facet exists when the module came from a file on disk.
           (when (and header-src-id
                      (crt:srcloc? lheader))
             (remember-legacy-source! session
                                      (crt:srcloc-source lheader)
                                      header-src-id))
           (when header-src-id
             (define file (path-source-id->file header-src-id))
             (when file
               (ensure-source-unit-file! session file lang)))

           (define tree-id (make-syntax-tree-id mid 0))
           (define tree
             (legacy-stx->syntax-tree tree-id (module-body-forms module-stx)))
           (define form-ids (syntax-tree-root-ids tree))
           (define protocol-forms (collect-protocol-forms tree))
           (define deps (protocol-form-deps protocol-forms))
           (define header
             (make-module-header mid header-src-id header-loc #f))
           (define draft
             (make-module-draft mid header tree-id form-ids))
           (define deps-value
             (make-source-deps deps (and entry-id (module-id=? mid entry-id))))

           (put-facet! session mid 'module/header header #:origin header-loc)
           (put-facet! session mid 'module/draft draft #:origin header-loc)
           (put-facet! session mid 'module/protocol-forms protocol-forms
                       #:origin header-loc)
           (put-facet! session mid 'module/deps deps-value #:origin header-loc)
           (put-facet! session mid 'syntax/tree tree #:origin header-loc)

           (session-legacy-set! session
                                (list 'legacy-reader-module mid)
                                module-stx)
           mid))))

(define (find-module-id-for-path mids path)
  (findf (lambda (mid)
           (equal? (module-id-path mid) path))
         mids))

(define (parse-module-forms modules)
  (for/list ([m (in-list modules)]
             #:when (legacy-module-id m))
    (cons m (legacy-module-id m))))

(define (register-parsed-modules! session parsed entry-id)
  (define resolver (session-source-resolver session))
  (filter
   values
   (parameterize ([current-legacy-source-id-resolver resolver])
     (for/list ([pr (in-list parsed)])
       (register-reader-module! session (car pr) entry-id)))))

;; ---------------------------------------------------------------------------
;; default syntax module paths

(define default-scheme-module-paths
  (case-lambda
    [() (default-scheme-module-paths srm:default-module-file-paths)]
    [(paths)
     (with-handlers ([exn:fail? (lambda (_e) '())])
       (map cadr (srm:load-default-module-infos paths)))]))

(define default-mixed-file-map-box (box #f))

(define (read-default-mixed-module-stx path)
  (call-with-values
      (lambda () (mixed:read-module-file path))
    (lambda (stx _deps _entry-mod) stx)))

(define (default-mixed-module-file-map)
  (or (unbox default-mixed-file-map-box)
      (let ([h (make-hash)])
        (for ([p (in-list mixed:default-module-file-paths)])
          (with-handlers ([exn:fail? (lambda (_e) (void))])
            (define stx (read-default-mixed-module-stx p))
            (define mid (legacy-module-id stx))
            (when mid
              (hash-set! h (module-id-path mid) (abs-file-path p)))))
        (set-box! default-mixed-file-map-box h)
        h)))

(define (default-mixed-module-paths)
  (with-handlers ([exn:fail? (lambda (_e) (default-scheme-module-paths))])
    (sort (hash-keys (default-mixed-module-file-map))
          string<?
          #:key symbol->string)))

(define (default-module-path->file mp)
  (hash-ref (default-mixed-module-file-map) mp #f))

(define (pick-non-default parsed defaults)
  (let loop ([xs (reverse parsed)])
    (cond
      [(null? xs) #f]
      [(member (module-id-path (cdar xs)) defaults) (loop (cdr xs))]
      [else (car xs)])))

(define (entry-module-path* e)
  (and (pair? e)
       (eq? (car e) 'entry-module)
       (pair? (cdr e))
       (cadr e)))

;; ---------------------------------------------------------------------------
;; public reader entries

(define (read-scheme-source! session su-in #:module-path [module-path #f])
  (register-scheme-reader-facets! session)
  (define su (struct-copy source-unit su-in [language 'scheme]))
  (define sid (source-unit-id su))
  (define legacy-name (source-unit-legacy-name su))
  (define text (source-unit-text su))
  (put-facet! session sid 'source/unit su
              #:origin (source-origin
                        (srcloc sid 0 (string-length text))))
  (remember-legacy-source! session legacy-name sid)
  (with-handlers ([exn:fail?
                   (lambda (e)
                     (commit-compat-exn! session e 'scheme-reader)
                     (values '() #f))])
    (define resolver (session-source-resolver session))
    (parameterize ([current-legacy-source-id-resolver resolver])
      (define modules
        (sr:read-program-string text legacy-name #:module-path module-path))
      (define parsed (parse-module-forms modules))
      (define defaults (default-scheme-module-paths))
      (define entry-id
        (or (and module-path
                 (find-module-id-for-path (map cdr parsed) module-path))
            (let ([pr (pick-non-default parsed defaults)])
              (and pr (cdr pr)))
            (and (pair? parsed) (cdar parsed))
            #f))
      (define module-ids (register-parsed-modules! session parsed entry-id))
      (values module-ids entry-id))))

(define (read-scheme-file! session path)
  (register-scheme-reader-facets! session)
  (define abs (abs-file-path path))
  (define sid (ensure-source-unit-file! session abs 'scheme))
  (remember-legacy-source! session (path->string abs) sid)
  (with-handlers ([exn:fail?
                   (lambda (e)
                     (commit-compat-exn! session e 'scheme-reader)
                     (values '() #f))])
    (define resolver (session-source-resolver session))
    (parameterize ([current-legacy-source-id-resolver resolver])
      (define-values (modules entry-mod)
        (sr:read-program-file abs))
      (define parsed (parse-module-forms modules))
      (define defaults (default-scheme-module-paths))
      (define entry-path (entry-module-path* entry-mod))
      (define entry-id
        (or (and entry-path
                 (find-module-id-for-path (map cdr parsed) entry-path))
            (let ([pr (pick-non-default parsed defaults)])
              (and pr (cdr pr)))
            (and (pair? parsed) (cdar parsed))
            #f))
      (define module-ids (register-parsed-modules! session parsed entry-id))
      (values module-ids entry-id))))

(define (read-mixed-source! session su-in #:module-path [module-path #f])
  (register-scheme-reader-facets! session)
  (define su su-in)
  (define sid (source-unit-id su))
  (define legacy-name (source-unit-legacy-name su))
  (define text (source-unit-text su))
  (put-facet! session sid 'source/unit su
              #:origin (source-origin
                        (srcloc sid 0 (string-length text))))
  (remember-legacy-source! session legacy-name sid)
  (with-handlers ([exn:fail?
                   (lambda (e)
                     (commit-compat-exn! session e 'scheme-reader)
                     (values '() #f))])
    (define resolver (session-source-resolver session))
    (parameterize ([current-legacy-source-id-resolver resolver])
      (define modules
        (mixed:read-program-string text legacy-name
                                   #:module-path module-path))
      (define parsed (parse-module-forms modules))
      (define defaults (default-mixed-module-paths))
      (define entry-id
        (or (and module-path
                 (find-module-id-for-path (map cdr parsed) module-path))
            (let ([pr (pick-non-default parsed defaults)])
              (and pr (cdr pr)))
            (and (pair? parsed) (cdar parsed))
            #f))
      (define module-ids (register-parsed-modules! session parsed entry-id))
      (values module-ids entry-id))))

(define (read-mixed-file! session path)
  (register-scheme-reader-facets! session)
  (define abs (abs-file-path path))
  (define sid (ensure-source-unit-file! session abs 'unknown))
  (remember-legacy-source! session (path->string abs) sid)
  (with-handlers ([exn:fail?
                   (lambda (e)
                     (commit-compat-exn! session e 'scheme-reader)
                     (values '() #f))])
    (define resolver (session-source-resolver session))
    (parameterize ([current-legacy-source-id-resolver resolver])
      (define-values (modules entry-mod)
        (mixed:read-program-file abs))
      (define parsed (parse-module-forms modules))
      (define defaults (default-mixed-module-paths))
      (define entry-path (entry-module-path* entry-mod))
      (define entry-id
        (or (and entry-path
                 (find-module-id-for-path (map cdr parsed) entry-path))
            (let ([pr (pick-non-default parsed defaults)])
              (and pr (cdr pr)))
            (and (pair? parsed) (cdar parsed))
            #f))
      (define module-ids (register-parsed-modules! session parsed entry-id))
      (values module-ids entry-id))))

(define (read-legacy-mixed-module-file session dep-module-path)
  (register-scheme-reader-facets! session)
  (with-handlers ([exn:fail?
                   (lambda (e)
                     (commit-compat-exn! session e 'scheme-reader)
                     #f)])
    (define resolver (session-source-resolver session))
    (parameterize ([current-legacy-source-id-resolver resolver])
      (define file
        (or (default-module-path->file dep-module-path)
            (rtp:module-path->file-path dep-module-path)))
      (define abs (abs-file-path file))
      (define-values (module-stx _deps _entry-mod)
        (mixed:read-module-file abs))
      (define mid (legacy-module-id module-stx))
      (when mid
        (ensure-source-unit-file! session abs (module-id-lang mid))
        (remember-legacy-source! session (path->string abs)
                                 (path-source-id abs))
        (register-reader-module! session module-stx #f))
      (and mid module-stx))))
