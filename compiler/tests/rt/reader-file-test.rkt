#lang racket/base

;; rt reader: language tag shorthand, s-exp module paths, relative require
;; resolution, and file dependency loading.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/list
         racket/path
         "../../common/api.rkt"
         "../../macro/api.rkt"
         "../../lang/rt/reader.rkt"
         "../../lang/rt/syntax.rkt")

(define host (hash 'rt-syntax rt-syntax-host-module))

(define (write-source path text)
  (call-with-output-file path
    #:exists 'replace
    (lambda (out) (display text out))))

(define default-module-path '#%rt-default-syntax)
(define-values (default-module-stx default-deps _default-entry)
  (read-module-file (car default-module-file-paths)))
(check-equal? default-deps '())

(define (find-module-stx forms mp)
  (findf (lambda (s)
           (and (pair? (stx->datum s))
                (equal? (cadr (stx->datum s)) mp)))
         forms))

;; ---------------------------------------------------------------------------
;; core path encoding

(check-equal? (file-path->module-path (string->path "/a/b/c.rt"))
              '(/ a b c.rt))
(check-true (module-path-absolute? '(/ a b c.rt)))
(check-false (module-path-absolute? '(a b c.rt)))
(check-equal? (path->string (module-path->file-path '(/ a b c.rt)))
              "/a/b/c.rt")
(check-equal? (path->string (module-path->file-path '(a b c.rt)))
              (path->string (build-path "a" "b" "c.rt")))

;; ---------------------------------------------------------------------------
;; first token `rt` wraps the body in a module with the default-syntax require

(define shorthand-forms
  (read-program-string
   "rt\n(provide wow)\n(define (wow (s64 x)) s64 (return x))\n"
   '<rt>
   #:module-path '(demo app.rt)))

(check-equal? (length shorthand-forms) 2)
(define shorthand-datum (stx->datum (find-module-stx shorthand-forms '(demo app.rt))))
(check-equal? (car shorthand-datum) 'module)
(check-equal? (cadr shorthand-datum) '(demo app.rt))
(check-equal? (caddr shorthand-datum) 'rt)
(check-true
 (and (member (list 'require default-module-path) (cdddr shorthand-datum)) #t))
(check-true (and (member '(provide wow) (cdddr shorthand-datum)) #t))
(check-true
 (ormap (lambda (f) (and (pair? f) (eq? (car f) 'define)))
        (cdddr shorthand-datum)))

;; A string path in require needs an absolute source module path.
(check-exn #rx"needs an absolute source module path"
           (lambda ()
             (read-program-string
              "rt\n(require \"../lib/util.rt\")\n(provide main)\n"
              '<rt>)))

;; An absolute module path itself supplies the directory; no base-address arg.
(define abs-string-forms
  (read-program-string
   "rt\n(require \"../lib/util.rt\")\n(provide main)\n"
   '<rt>
   #:module-path '(/ tmp src app.rt)))
(define abs-string-datum (stx->datum (find-module-stx abs-string-forms '(/ tmp src app.rt))))
(check-true
 (and (member '(require (/ tmp lib util.rt)) abs-string-datum) #t))

;; Absolute path strings do not need a source directory.
(define abs-raw-forms
  (read-program-string
   "rt\n(require \"/tmp/lib/util.rt\")\n(provide main)\n"
   '<rt>))
(define abs-raw-datum (stx->datum (find-module-stx abs-raw-forms '(<rt>))))
(check-true
 (and (member '(require (/ tmp lib util.rt)) abs-raw-datum) #t))

;; Core s-exp path lists work directly in module/require forms.
(define path-program
  (expand-program
   (read-program-string
    "(module (/ a b.rt) rt (provide x))
     (module (/ a c.rt) rt
       (require (only-in (/ a b.rt) x))
       (provide y))")
   #:host-modules host))
(check-equal? (program-expand-order path-program)
              (list default-module-path '(/ a b.rt) '(/ a c.rt)))

;; ---------------------------------------------------------------------------
;; file shorthand + relative require resolution + dependency loading

(define root (make-temporary-file "rt-reader-~a" 'directory))
(define lib-dir (build-path root "lib"))
(define src-dir (build-path root "src"))
(make-directory* lib-dir)
(make-directory* src-dir)
(define lib-path (build-path lib-dir "util.rt"))
(define app-path (build-path src-dir "app.rt"))

(write-source
 lib-path
 "rt
(provide inc)
(define (inc (s64 x)) s64 (return (+ x 1)))
")

(write-source
 app-path
 "rt
(require (only-in \"../lib/util.rt\" inc))
(require ../lib/util.rt)
(provide main)
(define (main) void (return))
")

(define abs-app (simplify-path (path->complete-path app-path) #f))
(define abs-lib (simplify-path (path->complete-path lib-path) #f))
(define app-mp (file-path->module-path abs-app))
(define lib-mp (file-path->module-path abs-lib))

(define-values (app-stx deps app-entry) (read-module-file app-path))
(check-equal? deps (list default-module-path lib-mp))
(check-equal? app-entry (entry-module app-mp))

(define app-datum (stx->datum app-stx))
(check-equal? (cadr app-datum) app-mp)
(check-equal? (caddr app-datum) 'rt)
(define require-forms
  (filter (lambda (f) (and (pair? f) (eq? (car f) 'require)))
          (cdddr app-datum)))
(check-true
 (and (member (list 'require (list 'only-in lib-mp 'inc)) require-forms) #t))
(check-true (and (member (list 'require lib-mp) require-forms) #t))
(check-true (and (member (list 'require default-module-path) require-forms) #t))

(define-values (program-forms program-entry) (read-program-file app-path))
(check-equal? (map (lambda (f) (cadr (stx->datum f))) program-forms)
              (list default-module-path lib-mp app-mp))
(check-equal? program-entry (entry-module app-mp))

(define expanded (expand-program program-forms #:host-modules host))
(check-equal? (program-expand-order expanded)
              (list default-module-path lib-mp app-mp))
(check-true (and (program-module expanded lib-mp) #t))
(check-true (and (program-module expanded app-mp) #t))

;; ---------------------------------------------------------------------------
;; macro-generated require/provide paths are normalized after expansion

(define macro-app-path (build-path src-dir "macro-app.rt"))
(write-source
 macro-app-path
 "rt
(define-syntax req (syntax-rules () ((_ p) (require p))))
(define-syntax reexport
  (syntax-rules () ((_ p) (provide (all-from-out p)))))
(req \"../lib/util.rt\")
(reexport \"../lib/util.rt\")
(provide main)
(define (main) void (return))
")

(define macro-app-mp
  (file-path->module-path
   (simplify-path (path->complete-path macro-app-path) #f)))
(define-values (macro-entry macro-deps macro-entry-module)
  (read-module-file macro-app-path))
(check-equal? macro-deps (list default-module-path))
(check-equal? macro-entry-module (entry-module macro-app-mp))

(define loaded '())
(define macro-expanded
  (expand-program
   (list default-module-stx macro-entry)
   #:host-modules host
   #:load-module
   (lambda (mp)
     (set! loaded (cons mp loaded))
     (define-values (m _deps _entry-module)
       (read-module-file (module-path->file-path mp)))
     m)))
(check-equal? loaded (list lib-mp))
(check-equal? (program-expand-order macro-expanded)
              (list default-module-path lib-mp macro-app-mp))
(define macro-datums
  (map stx->datum
       (module-syntax (program-module macro-expanded macro-app-mp))))
(check-true (and (member (list 'require lib-mp) macro-datums) #t))
(check-true
 (and (member (list 'provide (list 'all-from-out lib-mp)) macro-datums) #t))

;; ---------------------------------------------------------------------------
;; reader identifies the entry module; it does not choose the entry function

(define entry-path (build-path src-dir "entry.rt"))
(write-source
 entry-path
 "rt
(define (boot) void (return))
")

(define entry-mp
  (file-path->module-path
   (simplify-path (path->complete-path entry-path) #f)))
(define-values (entry-stx entry-deps entry-module-id)
  (read-module-file entry-path))
(check-equal? entry-deps (list default-module-path))
(check-true (entry-module? entry-module-id))
(check-equal? entry-module-id (entry-module entry-mp))
(check-equal? (entry-module-path entry-module-id) entry-mp)

(define-values (entry-program entry-program-module)
  (read-program-file entry-path))
(check-equal? entry-program-module (entry-module entry-mp))

;; Source-level replace/begin containers are normalized and contribute deps.
(define replace-app-path (build-path src-dir "replace-app.rt"))
(write-source
 replace-app-path
 "rt
(replace (require \"../lib/util.rt\"))
(begin (require ../lib/util.rt))
(provide main)
(define (main) void (return))
")
(define replace-app-mp
  (file-path->module-path
   (simplify-path (path->complete-path replace-app-path) #f)))
(define-values (replace-app-stx replace-app-deps replace-app-module)
  (read-module-file replace-app-path))
(check-equal? replace-app-deps (list default-module-path lib-mp))
(check-equal? replace-app-module (entry-module replace-app-mp))
(define replace-app-datum (stx->datum replace-app-stx))
(check-true
 (and (member (list 'replace (list 'require lib-mp))
              (cdddr replace-app-datum))
      #t))
(check-true
 (and (member (list 'begin (list 'require lib-mp))
              (cdddr replace-app-datum))
      #t))

;; Macro-generated replace(require string) is normalized after expansion.
(define macro-replace-path (build-path src-dir "macro-replace-app.rt"))
(write-source
 macro-replace-path
 "rt
(define-syntax req-replace
  (syntax-rules () ((_ p) (replace (require p)))))
(req-replace \"../lib/util.rt\")
(provide main)
(define (main) void (return))
")
(define-values (macro-replace-stx macro-replace-deps _entry)
  (read-module-file macro-replace-path))
(check-equal? macro-replace-deps (list default-module-path))
(define macro-replace-loaded '())
(define macro-replace-pe
  (expand-program
   (list default-module-stx macro-replace-stx)
   #:host-modules host
   #:load-module
   (lambda (mp)
     (set! macro-replace-loaded (cons mp macro-replace-loaded))
     (define-values (m _deps _entry)
       (read-module-file (module-path->file-path mp)))
     m)))
(define macro-replace-mp
  (file-path->module-path
   (simplify-path (path->complete-path macro-replace-path) #f)))
(check-equal? macro-replace-loaded (list lib-mp))
(define macro-replace-datums
  (map stx->datum
       (module-syntax (program-module macro-replace-pe macro-replace-mp))))
(check-true
 (and (member (list 'replace (list 'require lib-mp))
              macro-replace-datums)
      #t))

(delete-directory/files root)


;; ---------------------------------------------------------------------------
;; default syntax modules accept both the leading-`rt` shorthand and a full
;; `(module ... rt ...)` form.  The shorthand's module path is its absolute
;; file path, so dependency and injected require use the same path.

(define short-dir (make-temporary-file "rt-short-def-~a" 'directory))
(define short-def-path (build-path short-dir "short-def.rt"))
(write-source short-def-path
 "rt
(define-syntax triple (syntax-rules () ((_ x) (* x 3))))
(provide triple)\n")
(define short-def-mp
  (file-path->module-path
   (simplify-path (path->complete-path short-def-path) #f)))
(define short-forms
  (read-program-string
   "(module m rt (define-var (s64 a) (triple 2)) (provide a))"
   #:default-module-paths (list short-def-path)))
(define short-datums (map stx->datum short-forms))
(check-equal? (map cadr short-datums) (list short-def-mp 'm))
(check-equal?
 (findf (lambda (d) (and (pair? d) (eq? (car d) 'module) (equal? (cadr d) 'm)))
        short-datums)
 (list 'module 'm 'rt
       (list 'require short-def-mp)
       '(define-var (s64 a) (triple 2))
       '(provide a)))
(check-equal?
 (map stx->datum (module-syntax (program-module (expand-program short-forms) 'm)))
 (list (list 'require short-def-mp)
       '(define-var (s64 a) (* 2 3))
       '(provide a)))
(define short-app-path (build-path short-dir "short-app.rt"))
(write-source short-app-path
 "rt
(define-var (s64 a) (triple 2))
(provide a)\n")
(define short-app-mp
  (file-path->module-path
   (simplify-path (path->complete-path short-app-path) #f)))
(define-values (short-program short-entry)
  (read-program-file short-app-path
                     #:default-module-paths (list short-def-path)))
(check-equal? (map (lambda (s) (cadr (stx->datum s))) short-program)
              (list short-def-mp short-app-mp))
(check-equal? short-entry (entry-module short-app-mp))
(delete-directory/files short-dir)

;; ---------------------------------------------------------------------------
;; multiple default syntax modules: reader knows file paths, normalizes each
;; default module (shorthand or full module), and injects those module paths
;; into ordinary modules; default modules themselves are never self-injected.

(define defs-dir (make-temporary-file "rt-defs-~a" 'directory))
(define def1-path (build-path defs-dir "def1.rt"))
(define def2-path (build-path defs-dir "def2.rt"))
(write-source def1-path
  "(module #%test-def-1 rt
     (define-syntax one (syntax-rules () ((_ x) (+ x 1))))
     (provide one))\n")
(write-source def2-path
  "(module #%test-def-2 rt
     (define-syntax two (syntax-rules () ((_ x) (* x 2))))
     (provide two))\n")
(define multi-forms
  (read-program-string
   "(module m rt (define-var (s64 a) (one (two 3))) (provide a))"
   #:default-module-paths (list def1-path def2-path)))
(define multi-datums (map stx->datum multi-forms))
(check-equal? (map cadr multi-datums) '(#%test-def-1 #%test-def-2 m))
(define multi-m-datum
  (findf (lambda (d) (and (pair? d) (eq? (car d) 'module) (equal? (cadr d) 'm)))
         multi-datums))
(check-true
 (and (member '(require #%test-def-1 #%test-def-2) (cdddr multi-m-datum)) #t))
(define multi-def1-datum
  (findf (lambda (d)
           (and (pair? d) (eq? (car d) 'module)
                (equal? (cadr d) '#%test-def-1)))
         multi-datums))
(check-false
 (ormap (lambda (f) (and (pair? f) (eq? (car f) 'require)))
        (cdddr multi-def1-datum)))
(define multi-pe (expand-program multi-forms))
(check-equal?
 (map stx->datum (module-syntax (program-module multi-pe 'm)))
 '((require #%test-def-1 #%test-def-2)
   (define-var (s64 a) (+ (* 3 2) 1))
   (provide a)))

;; Reading a full default module form by itself does not inject a self-require
;; and does not prepend a duplicate builtin default module.
(define self-default-forms
  (read-program-string
   "(module #%rt-default-syntax rt
      (define-syntax local-m (syntax-rules () ((_ ) 1)))
      (provide local-m))"
   #:default-module-paths (list (car default-module-file-paths))))
(check-equal? (length self-default-forms) 1)
(define self-default-datum (stx->datum (car self-default-forms)))
(check-equal? (cadr self-default-datum) '#%rt-default-syntax)
(check-false
 (ormap (lambda (f) (and (pair? f) (eq? (car f) 'require)))
        (cdddr self-default-datum)))
(delete-directory/files defs-dir)

(printf "tests/rt/reader-file: ok\n")
