#lang racket/base

;; scheme module syntax normalization: shorthand wrapping, default syntax
;; modules, and protocol path resolution.
;;
;; This is the independent scheme reader implementation: it always uses
;; language `scheme` and the scheme default syntax module; there is no shared
;; reader core or language-policy parameter.

(provide default-module-file-paths
         program-forms-language
         module-form-syntax?
         module-form-path-datum
         module-form-language
         absolute-file-path
         normalize-program-forms
         read-default-module-info
         load-default-module-infos)

(require racket/list
         racket/path
         racket/runtime-path
         "../../../common/api.rkt"
         "../../../common/protocol-path.rkt"
         "error.rkt"
         "syntax.rkt"
         "datum.rkt")

(define-runtime-path lang-lib-dir "../../../../lang-lib")
(define default-module-file-paths
  (list (build-path lang-lib-dir "scheme-default-syntax.scm")))

(define reader-language 'scheme)
(define reader-language-name "scheme")

;; ---------------------------------------------------------------------------
;; top-level module and path handling

(define (module-form-syntax? s)
  (define elems (syntax-list-elements s))
  (and elems
       (>= (length elems) 4)
       (identifier? (car elems))
       (eq? (stx-e (car elems)) 'module)))

(define (module-path-stx path loc)
  (cond
    [(symbol? path) (atom-stx path loc)]
    [else
     (list-stx (for/list ([seg (in-list path)])
                 (atom-stx seg loc))
               (nil-stx loc) loc)]))

(define (absolute-file-path path)
  (define p (if (path? path) path (string->path path)))
  (simplify-path (path->complete-path p) #f))

(define (record-dependency! box mp)
  (unless (member mp (unbox box))
    (set-box! box (append (unbox box) (list mp)))))

(define (module-form-path-datum m)
  (define elems (syntax-list-elements m))
  (stx->datum (cadr elems)))

(define (module-form-language m)
  (define elems (syntax-list-elements m))
  (and elems (>= (length elems) 3)
       (let ([l (caddr elems)])
         (cond
           [(symbol? (stx-e l)) (stx-e l)]
           [else (stx->datum l)]))))

(define (form-language f)
  (cond
    [(not (stx? f)) #f]
    [(module-form-syntax? f) (module-form-language f)]
    [(and (symbol? (stx-e f)) (eq? (stx-e f) reader-language))
     reader-language]
    [else #f]))

(define (program-forms-language forms)
  (and (pair? forms) (form-language (car forms))))

(define (check-module-language! module-stx)
  (unless (eq? (module-form-language module-stx) reader-language)
    (raise-reader-error
     (format "~a reader cannot read module language: ~a"
             reader-language-name (module-form-language module-stx))
     (stx-srcloc module-stx))))

(define (normalize-body-form f source-dir deps-box)
  (case (syntax-head-symbol f)
    [(require provide)
     (define-values (f* ds) (resolve-protocol-form f source-dir))
     (for ([d (in-list ds)]) (record-dependency! deps-box d))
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

(define (normalize-module-stx module-stx source-dir deps-box)
  (define loc (stx-srcloc module-stx))
  (define elems (syntax-list-elements module-stx))
  (define header (take elems 3))
  (define body*
    (for/list ([f (in-list (drop elems 3))])
      (normalize-body-form f source-dir deps-box)))
  (syntax-list-rebuild (append header body*)
                       loc (stx-scopes module-stx) (stx-props module-stx)))

(define (inject-default-requires s default-mpaths)
  (cond
    [(not (module-form-syntax? s)) s]
    [else
     (define mp (module-form-path-datum s))
     (cond
       [(member mp default-mpaths) s]
       [(null? default-mpaths) s]
       [else
        (define loc (stx-srcloc s))
        (define elems (syntax-list-elements s))
        (define header (take elems 3))
        (define body (drop elems 3))
        (define injected
          (form-stx 'require
                    (for/list ([m (in-list default-mpaths)])
                      (module-path-stx m loc))
                    loc))
        (syntax-list-rebuild (append header (list injected) body)
                           loc (stx-scopes s) (stx-props s))])]))

(define (shorthand-tag? s)
  (and (stx? s) (identifier? s)
       (eq? (stx-e s) reader-language)))

(define (wrap-shorthand forms module-path)
  (define tag (car forms))
  (define body (cdr forms))
  (define loc (stx-srcloc tag))
  (define path-s (module-path-stx module-path loc))
  (define lang-s (atom-stx reader-language loc))
  (form-stx 'module (cons path-s (cons lang-s body)) loc))

(define (default-shorthand-module-path name)
  (list (if (symbol? name)
            name
            (string->symbol (format "<~a>" reader-language-name)))))

(define (normalize-program-forms forms name module-path default-infos)
  (define deps-box (box '()))
  (define default-mpaths (map cadr default-infos))
  (cond
    [(and (pair? forms) (shorthand-tag? (car forms)))
     (define mp (or module-path (default-shorthand-module-path name)))
     (define wrapped (inject-default-requires
                      (wrap-shorthand forms mp) default-mpaths))
     (define module-stx
       (normalize-module-stx wrapped (module-source-directory mp) deps-box))
     (values (list module-stx) (unbox deps-box))]
    [else
     (define seen-paths (make-hash))
     (define modules
       (for/list ([f (in-list forms)])
         (define m (inject-default-requires f default-mpaths))
         (if (module-form-syntax? m)
             (let* ([_ (check-module-language! m)]
                    [mp (module-form-path-datum m)]
                    [key (module-path-canonical mp)]
                    ;; A file-mode module usually declares a relative/symbol
                    ;; path, while relative requires still resolve against the
                    ;; file's directory supplied as `module-path`.
                    [source-dir
                     (or (module-source-directory mp)
                         (and module-path
                              (module-source-directory module-path)))])
               (when (hash-has-key? seen-paths key)
                 (raise-reader-error
                  (format "duplicate module path: ~a" mp)
                  (stx-srcloc m)))
               (hash-set! seen-paths key #t)
               (normalize-module-stx m source-dir deps-box))
             m)))
     (values modules (unbox deps-box))]))

(define (read-default-module-info path)
  (define abs (absolute-file-path path))
  (define name (path->string abs))
  (unless (file-exists? abs)
    (raise-reader-error
     (format "default syntax module file not found: ~a" abs)
     (srcloc name 0 0)))
  (define forms
    (call-with-input-file abs
      (lambda (in) (read-datum-forms in name))))
  (define-values (modules _deps)
    (normalize-program-forms forms name (file-path->module-path abs) '()))
  (unless (and (= (length modules) 1) (module-form-syntax? (car modules)))
    (raise-reader-error
     "default syntax module file must contain exactly one module (module ... or language shorthand)"
     (srcloc name 0 0)))
  (define module-stx (car modules))
  (check-module-language! module-stx)
  (define mp (module-form-path-datum module-stx))
  (list abs mp module-stx))

(define (load-default-module-infos paths)
  (define infos (for/list ([p (in-list paths)]) (read-default-module-info p)))
  (define mps (map cadr infos))
  (unless (= (length mps) (length (remove-duplicates mps)))
    (raise-reader-error
     (format "duplicate default syntax module path: ~a"
             (remove-duplicates
              (for/list ([mp (in-list mps)]
                         #:when (> (count equal? mps mp) 1))
                mp)))
     (srcloc '<default-modules> 0 0)))
  infos)
