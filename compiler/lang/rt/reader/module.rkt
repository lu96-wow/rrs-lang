#lang racket/base

;; rt module syntax normalization: shorthand wrapping, default syntax modules,
;; and protocol path resolution.

(provide default-module-file-paths
         current-reader-language
         module-form-syntax?
         module-form-path-datum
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

;; Default syntax modules are ordinary rt modules living outside the compiler.
;; The reader only knows their file paths; their module paths come from the
;; same normalization as ordinary modules (shorthand `rt` uses the absolute
;; file path, a full `(module ... rt ...)` uses its declared path).
(define-runtime-path lang-lib-dir "../../../../lang-lib")
(define default-module-file-paths
  (list (build-path lang-lib-dir "rt-default-syntax.rt")))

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

(define (normalize-body-form f source-dir deps-box)
  (case (syntax-head-symbol f)
    [(require provide)
     (define-values (f* ds) (resolve-protocol-form f source-dir))
     (for ([d (in-list ds)]) (record-dependency! deps-box d))
     f*]
    [(begin)
     (define els (syntax-list-elements f))
     (if els
         (list-stx
          (cons (car els)
                (for/list ([x (in-list (cdr els))])
                  (normalize-body-form x source-dir deps-box)))
          (nil-stx (stx-srcloc f))
          (stx-srcloc f))
         f)]
    [(replace)
     (define els (syntax-list-elements f))
     (if (and els (= (length els) 2))
         (list-stx
          (list (car els)
                (normalize-body-form (cadr els) source-dir deps-box))
          (nil-stx (stx-srcloc f))
          (stx-srcloc f))
         f)]
    [else f]))

(define (normalize-module-stx module-stx source-dir deps-box)
  (define loc (stx-srcloc module-stx))
  (define elems (syntax-list-elements module-stx))
  (define header (take elems 3))
  (define body*
    (for/list ([f (in-list (drop elems 3))])
      (normalize-body-form f source-dir deps-box)))
  (list-stx (append header body*) (nil-stx loc) loc))

(define (inject-default-requires s require-mpaths default-mpaths)
  (cond
    [(not (module-form-syntax? s)) s]
    [else
     (define mp (module-form-path-datum s))
     (cond
       [(member mp default-mpaths) s] ; never inject a default module into itself
       [(null? require-mpaths) s]
       [else
        (define loc (stx-srcloc s))
        (define elems (syntax-list-elements s))
        (define header (take elems 3))
        (define body (drop elems 3))
        (define injected
          (form-stx 'require
                    (for/list ([m (in-list require-mpaths)])
                      (module-path-stx m loc))
                    loc))
        (list-stx (append header (list injected) body) (nil-stx loc) loc)])]))

;; Reader language policy: rt is the default; scheme reader binds 'scheme.
(define current-reader-language (make-parameter 'rt))

(define (shorthand-tag? s)
  (and (stx? s) (identifier? s)
       (eq? (stx-e s) (current-reader-language))))

(define (wrap-shorthand forms module-path)
  (define tag (car forms))
  (define body (cdr forms))
  (define loc (stx-srcloc tag))
  (define path-s (module-path-stx module-path loc))
  (define lang-s (atom-stx (current-reader-language) loc))
  (form-stx 'module (cons path-s (cons lang-s body)) loc))

(define (default-shorthand-module-path name)
  (list (if (symbol? name) name '<rt>)))

(define (normalize-program-forms forms name module-path default-infos)
  (define deps-box (box '()))
  (define require-mpaths (map cadr default-infos))
  (define default-mpaths require-mpaths)
  (cond
    [(and (pair? forms) (shorthand-tag? (car forms)))
     (define mp (or module-path (default-shorthand-module-path name)))
     (define wrapped (inject-default-requires
                      (wrap-shorthand forms mp) require-mpaths default-mpaths))
     (define module-stx
       (normalize-module-stx wrapped (module-source-directory mp) deps-box))
     (values (list module-stx) (unbox deps-box))]
    [else
     (define modules
       (for/list ([f (in-list forms)])
         (define m (inject-default-requires f require-mpaths default-mpaths))
         (if (module-form-syntax? m)
             (let ([mp (module-form-path-datum m)])
               (normalize-module-stx m (module-source-directory mp) deps-box))
             m)))
     (values modules (unbox deps-box))]))

;; Each default module is normalized exactly like an ordinary module, except
;; that no default requires are injected into it (it is itself a default
;; module).  Both the leading-`rt` shorthand and a full `(module ... rt ...)`
;; form are accepted.  For the shorthand, the module path is the absolute file
;; path; for a full module, it is the declared module path.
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
     "default syntax module file must contain exactly one rt module (module ... or rt shorthand)"
     (srcloc name 0 0)))
  (define module-stx (car modules))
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
