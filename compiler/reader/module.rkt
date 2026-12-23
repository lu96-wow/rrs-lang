#lang racket/base

;; Shared module normalization parameterized by an explicit reader policy.

(provide
 default-module-info? default-module-info
 default-module-info-file default-module-info-path default-module-info-stx
 module-form? module-form-path module-form-language
 module-form-path-datum
 absolute-file-path
 load-default-module-infos
 normalize-program-forms
 module-path-syntax)

(require racket/list
         racket/path
         "../common/api.rkt"
         "../common/diagnostics.rkt"
         "policy.rkt"
         "syntax.rkt"
         "datum.rkt"
         "error.rkt")

;; ---------------------------------------------------------------------------
;; module form helpers

(define (module-form? s)
  (define els (syntax-list-elements s))
  (and els
       (>= (length els) 4)
       (identifier? (car els))
       (eq? (stx-e (car els)) 'module)))

(define (module-form-path-datum m)
  (define els (syntax-list-elements m))
  (stx->datum (cadr els)))

(define (module-form-path m)
  (datum->module-path (module-form-path-datum m)))

(define (module-form-language m)
  (define els (syntax-list-elements m))
  (define l (caddr els))
  (and (identifier? l) (stx-e l)))

(define (module-path-syntax p ctx)
  (datum->syntax/context ctx (module-path->datum p)))

(define (absolute-file-path path)
  (define p (if (path? path) path (string->path path)))
  (simplify-path (path->complete-path p) #f))

;; ---------------------------------------------------------------------------
;; body normalization

(define (normalize-body-form f source-dir deps-box)
  (case (syntax-head-symbol f)
    [(require provide)
     (define-values (f* ds) (resolve-protocol-form f source-dir))
     (for ([d (in-list ds)]) (record-protocol-dependency! deps-box d))
     f*]
    [(begin)
     (define els (syntax-list-elements f))
     (if els
         (syntax-list-rebuild
          (cons (car els)
                (for/list ([x (in-list (cdr els))])
                  (normalize-body-form x source-dir deps-box)))
          (stx-srcloc f) (stx-scopes f) (stx-props f))
         f)]
    [(replace)
     (define els (syntax-list-elements f))
     (if (and els (= (length els) 2))
         (syntax-list-rebuild
          (list (car els)
                (normalize-body-form (cadr els) source-dir deps-box))
          (stx-srcloc f) (stx-scopes f) (stx-props f))
         f)]
    [else f]))

(define (check-module-language! m policy)
  (define lang (module-form-language m))
  (define want (reader-policy-language policy))
  (unless (eq? lang want)
    (raise-reader-error
     (format "~a reader cannot read module language: ~a" want lang)
     (stx-srcloc m))))

(define (path-syntax p ctx)
  (datum->syntax/context ctx (module-path->datum p)))

(define (normalize-module-stx module-stx source-dir deps-box)
  (define loc (stx-srcloc module-stx))
  (define elems (syntax-list-elements module-stx))
  (define path-stx (cadr elems))
  (define lang-stx (caddr elems))
  (define p (module-form-path module-stx))
  (define p* (path-syntax p path-stx))
  (define body*
    (for/list ([f (in-list (drop elems 3))])
      (normalize-body-form f source-dir deps-box)))
  (syntax-list-rebuild (append (list (car elems) p* lang-stx) body*) loc
                        (stx-scopes module-stx) (stx-props module-stx)))

;; ---------------------------------------------------------------------------
;; shorthand and default syntax injection

(define (shorthand-tag? s policy)
  (and (stx? s)
       (identifier? s)
       (eq? (stx-e s) (reader-policy-language policy))))

(define (default-shorthand-module-path name policy)
  (datum->module-path
   (list (if (symbol? name)
             name
             (string->symbol
              (format "<~a>" (reader-policy-language policy)))))))

(define (wrap-shorthand forms module-path policy)
  (define tag (car forms))
  (define lang (reader-policy-language policy))
  (define loc (stx-srcloc tag))
  (define path-s (path-syntax module-path tag))
  (define lang-s (atom-stx lang loc))
  (form-stx 'module (cons path-s (cons lang-s (cdr forms))) loc))

(define (inject-default-requires s default-mpaths)
  (cond
    [(not (module-form? s)) s]
    [(null? default-mpaths) s]
    [else
     (define p (module-form-path s))
     (if (for/or ([mp (in-list default-mpaths)]) (module-path=? p mp))
         s
         (let* ([loc (stx-srcloc s)]
                [elems (syntax-list-elements s)]
                [header (take elems 3)]
                [body (drop elems 3)]
                [injected
                 (form-stx 'require
                           (for/list ([mp (in-list default-mpaths)])
                             (path-syntax mp s))
                           loc)])
           (syntax-list-rebuild (append header (list injected) body)
                                loc (stx-scopes s) (stx-props s))))]))

;; ---------------------------------------------------------------------------
;; default module loading

(struct default-module-info (file path stx))

(define (read-default-module-info path policy)
  (define abs (absolute-file-path path))
  (define name (path->string abs))
  (unless (file-exists? abs)
    (raise-reader-error
     (format "default syntax module file not found: ~a" abs)
     (srcloc name 0 0)))
  (define forms
    (call-with-input-file abs
      (lambda (in) (read-datum-forms in name policy))))
  (define-values (modules _deps)
    (normalize-program-forms forms name (file-path->module-path abs)
                             '() policy))
  (unless (and (= (length modules) 1) (module-form? (car modules)))
    (raise-reader-error
     "default syntax module file must contain exactly one module"
     (srcloc name 0 0)))
  (define module-stx (car modules))
  (check-module-language! module-stx policy)
  (define mp (module-form-path module-stx))
  (default-module-info abs mp module-stx))

(define (load-default-module-infos policy paths)
  (define infos
    (for/list ([p (in-list paths)]) (read-default-module-info p policy)))
  (define keys (map (lambda (i) (module-path-key (default-module-info-path i))) infos))
  (unless (= (length keys) (length (remove-duplicates keys)))
    (raise-reader-error
     (format "duplicate default syntax module path: ~a"
             (remove-duplicates
              (for/list ([mp (in-list keys)]
                         #:when (> (count equal? keys mp) 1))
                mp)))
     (srcloc '<default-modules> 0 0)))
  infos)

;; ---------------------------------------------------------------------------
;; program normalization

(define (normalize-program-forms forms name module-path default-infos policy)
  (define deps-box (box '()))
  (define default-mpaths (map default-module-info-path default-infos))
  (cond
    [(and (pair? forms) (shorthand-tag? (car forms) policy))
     (define mp
       (cond
         [(module-path? module-path) module-path]
         [(or (symbol? module-path) (list? module-path))
          (datum->module-path module-path)]
         [else (default-shorthand-module-path name policy)]))
     (define wrapped (wrap-shorthand forms mp policy))
     (define normalized
       (normalize-module-stx wrapped (module-source-directory mp) deps-box))
     ;; Inject default requires after normalization so their reserved module
     ;; paths are not rewritten relative to the user file directory/deps.
     (define module-stx (inject-default-requires normalized default-mpaths))
     (values (list module-stx) (unbox deps-box))]
    [else
     (define file-source-dir
       (and (module-path? module-path) (module-source-directory module-path)))
     (define seen-paths (make-hash))
     (define modules
       (for/list ([f (in-list forms)])
         (cond
           [(module-form? f)
            (check-module-language! f policy)
            (define mp (module-form-path f))
            (define key (module-path-key mp))
            (when (hash-has-key? seen-paths key)
              (raise-reader-error
               (format "duplicate module path: ~a" (module-path->datum mp))
               (stx-srcloc f)))
            (hash-set! seen-paths key #t)
            (define source-dir
              (or (module-source-directory mp) file-source-dir))
            (define normalized
              (normalize-module-stx f source-dir deps-box))
            ;; Inject after normalization so default module path syntax is not
            ;; resolved relative to the user source directory.
            (inject-default-requires normalized default-mpaths)]
           [else (inject-default-requires f default-mpaths)])))
     (values modules (unbox deps-box))]))
