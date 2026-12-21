#lang racket/base

;; Layer 1 rt reader translator.
;;
;; Reads rt source/files through the compat reader kernel, bridges syntax to
;; core syntax-tree/module records, and writes reader facets into the session
;; store. Legacy syntax objects are kept only in session-private legacy slots.

(provide register-reader-facets!
         read-rt-source!
         read-rt-file!
         read-legacy-module-file
         ;; helpers
         session-source-resolver
         ensure-source-unit-file!
         legacy-module-id
         default-module-paths)

(require racket/file
         racket/list
         racket/path
         racket/string
         "../../core/info/api.rkt"
         "../../core/module.rkt"
         "../../core/syntax.rkt"
         "../../driver/session.rkt"
         "../bridge-syntax.rkt"
         "../views.rkt"
         (prefix-in c: "../../compat/compiler/common/api.rkt")
         (prefix-in cr: "../../compat/frontend/reader.rkt")
         (prefix-in crm: "../../compat/frontend/reader/module.rkt"))

;; ---------------------------------------------------------------------------
;; facet registration

(define (register-reader-facets! session)
  (define store (session-store session))
  (for ([schema
         (list
          (make-facet-schema 'source/unit 'source 'one 'source-unit
                             #:producer 'frontend-reader
                             #:views '(sexp summary))
          (make-facet-schema 'module/header 'module 'one 'module-header
                             #:producer 'frontend-reader
                             #:views '(sexp summary))
          (make-facet-schema 'module/draft 'module 'one 'module-draft
                             #:producer 'frontend-reader
                             #:views '(sexp summary))
          (make-facet-schema 'module/protocol-forms 'module 'collection
                             'protocol-form-list
                             #:producer 'frontend-reader
                             #:views '(sexp summary))
          (make-facet-schema 'module/deps 'module 'one 'source-deps
                             #:producer 'frontend-reader
                             #:views '(sexp summary))
          (make-facet-schema 'syntax/tree 'module 'one 'syntax-tree
                             #:producer 'frontend-reader
                             #:views '(sexp summary)))])
    (register-schema! store schema))
  (register-reader-views! session)
  (void))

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
;; legacy source-id mapping (session-private)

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

(define (commit-compat-exn! session e owner)
  (define resolver (session-source-resolver session))
  (for ([d (in-list (legacy-exn->new-diagnostics
                     e #:owner owner #:resolver resolver))])
    (store-add-diagnostic! (session-store session) d)))

;; ---------------------------------------------------------------------------
;; source units

(define (normalize-source-unit su)
  (struct-copy source-unit su [language 'rt]))

(define (ensure-source-unit-file! session abs-path)
  (define abs
    (simplify-path
     (path->complete-path
      (if (path? abs-path) abs-path (string->path abs-path)))
     #f))
  (define sid (path-source-id abs))
  (unless (store-has? (session-store session) sid 'source/unit)
    (when (file-exists? abs)
      (define text
        (with-handlers ([exn:fail? (lambda (_e) #f)])
          (file->string abs)))
      (when text
        (define su (make-source-unit sid 'rt text (path->string abs)))
        (put-facet! session sid 'source/unit su
                    #:origin (source-origin
                              (srcloc sid 0 (string-length text))))
        (remember-legacy-source! session (path->string abs) sid))))
  sid)

(define (path-source-id->file abs-string)
  (and (string? abs-string)
       (let ([p (string->path abs-string)])
         (and (absolute-path? p)
              (simplify-path p #f)))))

;; ---------------------------------------------------------------------------
;; module syntax helpers

(define (legacy-module-id module-stx)
  (and (c:stx? module-stx)
       (let ([els (c:syntax-list-elements module-stx)])
         (and els
              (>= (length els) 3)
              (c:identifier? (car els))
              (eq? (c:stx-e (car els)) 'module)
              (let* ([path (c:stx->datum (cadr els))]
                     [lang (c:stx-e (caddr els))])
                (and (c:module-path? path)
                     (symbol? lang)
                     (module-id path lang)))))))

(define (module-body-forms module-stx)
  (define els (c:syntax-list-elements module-stx))
  (if (and els (>= (length els) 3))
      (drop els 3)
      '()))

(define default-module-paths
  (case-lambda
    [() (default-module-paths crm:default-module-file-paths)]
    [(paths)
     (with-handlers ([exn:fail? (lambda (_e) '())])
       (map cadr (crm:load-default-module-infos paths)))]))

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
              [store (session-store session)])
         (parameterize ([current-legacy-source-id-resolver resolver])
           (define lheader (c:stx-srcloc module-stx))
           (define header-loc (legacy-srcloc->srcloc lheader))
           (define header-src-id
             (cond
               [header-loc (srcloc-source-id header-loc)]
               [else #f]))
           ;; Make sure dependency/default module source units are registered
           ;; when their source file exists on disk.
           (when (and header-src-id
                      (eq? (source-id-kind header-src-id) 'path))
             (define maybe-file
               (path-source-id->file (source-id-value header-src-id)))
             (when (and maybe-file (file-exists? maybe-file))
               (ensure-source-unit-file! session maybe-file)))
           (when (and (c:srcloc? lheader) header-src-id)
             (remember-legacy-source! session
                                      (c:srcloc-source lheader)
                                      header-src-id))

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
  (parameterize ([current-legacy-source-id-resolver resolver])
    (for/list ([pr (in-list parsed)])
      (register-reader-module! session (car pr) entry-id))))

;; ---------------------------------------------------------------------------
;; optional `(rt ...)` wrapper normalization

(define (space-char? c)
  (and (char? c) (char-whitespace? c)))

(define (find-matching-close s open-idx)
  (define n (string-length s))
  (define (skip-line i)
    (cond
      [(>= i n) i]
      [(char=? (string-ref s i) #\newline) (add1 i)]
      [else (skip-line (add1 i))]))
  (define (skip-block i depth)
    (cond
      [(>= i n) n]
      [(and (< (add1 i) n)
            (char=? (string-ref s i) #\#)
            (char=? (string-ref s (add1 i)) #\|))
       (skip-block (+ i 2) (add1 depth))]
      [(and (< (add1 i) n)
            (char=? (string-ref s i) #\|)
            (char=? (string-ref s (add1 i)) #\#))
       (if (= depth 1) (+ i 2) (skip-block (+ i 2) (sub1 depth)))]
      [else (skip-block (add1 i) depth)]))
  (define (skip-string i)
    (cond
      [(>= i n) n]
      [(char=? (string-ref s i) #\\) (skip-string (+ i 2))]
      [(char=? (string-ref s i) #\") (add1 i)]
      [else (skip-string (add1 i))]))
  (let loop ([i (add1 open-idx)] [depth 1])
    (cond
      [(>= i n) #f]
      [else
       (define c (string-ref s i))
       (cond
         [(char=? c #\;) (loop (skip-line (add1 i)) depth)]
         [(and (char=? c #\#)
               (< (add1 i) n)
               (char=? (string-ref s (add1 i)) #\|))
          (loop (skip-block (+ i 2) 1) depth)]
         [(char=? c #\") (loop (skip-string (add1 i)) depth)]
         [(memv c '(#\( #\[ #\{)) (loop (add1 i) (add1 depth))]
         [(memv c '(#\) #\] #\}))
          (if (= depth 1) i (loop (add1 i) (sub1 depth)))]
         [else (loop (add1 i) depth)])])))

(define (maybe-unwrap-rt-wrapper text)
  (define n (string-length text))
  (define start
    (let loop ([i 0])
      (cond
        [(>= i n) #f]
        [(space-char? (string-ref text i)) (loop (add1 i))]
        [else i])))
  (and start
       (<= (+ start 4) n)
       (char=? (string-ref text start) #\()
       (string=? (substring text (add1 start) (+ start 3)) "rt")
       (let ([after (string-ref text (+ start 3))])
         (or (space-char? after)
             (char=? after #\))))
       (let ([close (find-matching-close text start)])
         (and close
              (for/and ([i (in-range (add1 close) n)])
                (space-char? (string-ref text i)))
              (list->string
               (for/list ([ch (in-string text)] [i (in-naturals)])
                 (if (or (= i start) (= i close)) #\space ch)))))))

(define (read-file-text/maybe path)
  (with-handlers ([exn:fail? (lambda (_e) #f)])
    (and (file-exists? path) (file->string path))))

;; ---------------------------------------------------------------------------
;; public reader entries

(define (read-rt-source! session source-unit #:module-path [module-path #f])
  (register-reader-facets! session)
  (define su (normalize-source-unit source-unit))
  (define sid (source-unit-id su))
  (define legacy-name
    (let ([v (source-id-value sid)])
      (if (path? v) (path->string v) v)))
  (put-facet! session sid 'source/unit su
              #:origin (source-origin
                        (srcloc sid 0 (string-length (source-unit-text su)))))
  (remember-legacy-source! session legacy-name sid)
  (with-handlers ([exn:fail?
                   (lambda (e)
                     (commit-compat-exn! session e 'frontend-reader)
                     (values '() #f))])
    (define resolver (session-source-resolver session))
    (parameterize ([current-legacy-source-id-resolver resolver])
      (define read-text
        (or (maybe-unwrap-rt-wrapper (source-unit-text su))
            (source-unit-text su)))
      (define modules
        (cr:read-program-string read-text
                                legacy-name
                                #:module-path module-path))
      (define parsed (parse-module-forms modules))
      (define defaults (default-module-paths))
      (define entry-id
        (cond
          [(and module-path
                (find-module-id-for-path (map cdr parsed) module-path))
           => (lambda (mid) mid)]
          [(findf (lambda (pr)
                    (not (member (module-id-path (cdr pr)) defaults)))
                  parsed)
           => cdr]
          [(pair? parsed) (cdar parsed)]
          [else #f]))
      (define module-ids (register-parsed-modules! session parsed entry-id))
      (values module-ids entry-id))))

(define (read-rt-file! session path)
  (register-reader-facets! session)
  (define abs
    (simplify-path
     (path->complete-path
      (if (path? path) path (string->path path)))
     #f))
  (define sid (ensure-source-unit-file! session abs))
  (remember-legacy-source! session (path->string abs) sid)
  (with-handlers ([exn:fail?
                   (lambda (e)
                     (commit-compat-exn! session e 'frontend-reader)
                     (values '() #f))])
    (define resolver (session-source-resolver session))
    (parameterize ([current-legacy-source-id-resolver resolver])
      (define raw-text (read-file-text/maybe abs))
      (define wrapped-text
        (and raw-text (maybe-unwrap-rt-wrapper raw-text)))
      (define-values (modules entry-mod)
        (if wrapped-text
            (let ([ms (cr:read-program-string
                       wrapped-text
                       (path->string abs)
                       #:module-path (cr:file-path->module-path abs))])
              (define target
                (or (findf (lambda (m)
                             (equal? (legacy-module-id m)
                                     (module-id (cr:file-path->module-path abs)
                                                'rt)))
                           ms)
                    (findf (lambda (m)
                             (legacy-module-id m))
                           ms)))
              (values ms (and target
                              (c:entry-module
                               (module-id-path (legacy-module-id target))))))
            (cr:read-program-file abs)))
      (define parsed (parse-module-forms modules))
      (define entry-path
        (and entry-mod (c:entry-module? entry-mod)
             (c:entry-module-path entry-mod)))
      (define entry-id
        (or (and entry-path
                 (find-module-id-for-path (map cdr parsed) entry-path))
            (let ([defaults (default-module-paths)])
              (and (findf (lambda (pr)
                            (not (member (module-id-path (cdr pr)) defaults)))
                          parsed)
                   (cdar (filter (lambda (pr)
                                   (not (member (module-id-path (cdr pr))
                                                defaults)))
                                 parsed))))
            (and (pair? parsed) (cdar parsed))))
      (define module-ids (register-parsed-modules! session parsed entry-id))
      (values module-ids entry-id))))

(define (read-legacy-module-file session dep-module-path)
  (register-reader-facets! session)
  (define file (cr:module-path->file-path dep-module-path))
  (define abs
    (simplify-path
     (path->complete-path (if (path? file) file (string->path file)))
     #f))
  (define sid (ensure-source-unit-file! session abs))
  (remember-legacy-source! session (path->string abs) sid)
  (with-handlers ([exn:fail?
                   (lambda (e)
                     (commit-compat-exn! session e 'frontend-reader)
                     #f)])
    (define resolver (session-source-resolver session))
    (parameterize ([current-legacy-source-id-resolver resolver])
      (define raw-text (read-file-text/maybe abs))
      (define wrapped-text
        (and raw-text (maybe-unwrap-rt-wrapper raw-text)))
      (define module-stx
        (if wrapped-text
            (let ([ms (cr:read-program-string
                       wrapped-text (path->string abs)
                       #:module-path dep-module-path)])
              (or (findf (lambda (m)
                           (equal? (legacy-module-id m)
                                   (module-id dep-module-path 'rt)))
                         ms)
                  (findf (lambda (m)
                           (legacy-module-id m))
                         ms)))
            (let-values ([(m _deps _entry-mod)
                          (cr:read-module-file abs)])
              m)))
      (when (and module-stx (legacy-module-id module-stx))
        (register-reader-module! session module-stx #f))
      module-stx)))
