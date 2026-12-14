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
;; first token `rt` wraps the body in a module with an injected rt-syntax

(define shorthand-forms
  (read-program-string
   "rt\n(provide wow)\n(define (wow (s64 x)) s64 (return x))\n"
   '<rt>
   #:module-path '(demo app.rt)))

(check-equal? (length shorthand-forms) 1)
(define shorthand-datum (stx->datum (car shorthand-forms)))
(check-equal? (car shorthand-datum) 'module)
(check-equal? (cadr shorthand-datum) '(demo app.rt))
(check-equal? (caddr shorthand-datum) 'rt)
(check-true (and (member '(require rt-syntax) (cdddr shorthand-datum)) #t))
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
(define abs-string-datum (stx->datum (car abs-string-forms)))
(check-true
 (and (member '(require (/ tmp lib util.rt)) abs-string-datum) #t))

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
              '((/ a b.rt) (/ a c.rt)))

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
(check-equal? deps (list lib-mp))
(check-false app-entry)

(define app-datum (stx->datum app-stx))
(check-equal? (cadr app-datum) app-mp)
(check-equal? (caddr app-datum) 'rt)
(define require-forms
  (filter (lambda (f) (and (pair? f) (eq? (car f) 'require)))
          (cdddr app-datum)))
(check-true
 (and (member (list 'require (list 'only-in lib-mp 'inc)) require-forms) #t))
(check-true (and (member (list 'require lib-mp) require-forms) #t))
(check-true (and (member '(require rt-syntax) require-forms) #t))

(define-values (program-forms program-entry) (read-program-file app-path))
(check-equal? (map (lambda (f) (cadr (stx->datum f))) program-forms)
              (list lib-mp app-mp))
(check-false program-entry)

(define expanded (expand-program program-forms #:host-modules host))
(check-equal? (program-expand-order expanded) (list lib-mp app-mp))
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

(define-values (macro-entry macro-deps macro-entry-id)
  (read-module-file macro-app-path))
(check-equal? macro-deps '())
(check-false macro-entry-id)

(define loaded '())
(define macro-expanded
  (expand-program
   (list macro-entry)
   #:host-modules host
   #:load-module
   (lambda (mp)
     (set! loaded (cons mp loaded))
     (define-values (m _deps _entry)
       (read-module-file (module-path->file-path mp)))
     m)))
(define macro-app-mp
  (file-path->module-path
   (simplify-path (path->complete-path macro-app-path) #f)))
(check-equal? loaded (list lib-mp))
(check-equal? (program-expand-order macro-expanded)
              (list lib-mp macro-app-mp))
(define macro-datums
  (map stx->datum
       (module-syntax (program-module macro-expanded macro-app-mp))))
(check-true (and (member (list 'require lib-mp) macro-datums) #t))
(check-true
 (and (member (list 'provide (list 'all-from-out lib-mp)) macro-datums) #t))

;; ---------------------------------------------------------------------------
;; bind-rt-entry produces an independent entry identifier datum

(define entry-path (build-path src-dir "entry.rt"))
(write-source
 entry-path
 "rt
(bind-rt-entry boot)
(define (boot) void (return))
")

(define entry-mp
  (file-path->module-path
   (simplify-path (path->complete-path entry-path) #f)))
(define-values (entry-stx entry-deps entry-data)
  (read-module-file entry-path))
(check-equal? entry-deps '())
(check-true (entry-id? entry-data))
(check-equal? entry-data (entry-id entry-mp 'boot))
(check-equal? (entry-id-module-path entry-data) entry-mp)
(check-equal? (entry-id-name entry-data) 'boot)
(define entry-body-datum (stx->datum entry-stx))
(check-false
 (ormap (lambda (f) (and (pair? f) (eq? (car f) 'bind-rt-entry)))
        (cdddr entry-body-datum)))

(define-values (entry-program entry-program-entry)
  (read-program-file entry-path))
(check-equal? entry-program-entry (entry-id entry-mp 'boot))

(check-exn #rx"duplicate bind-rt-entry"
           (lambda ()
             (write-source
              entry-path
              "rt
(bind-rt-entry a)
(bind-rt-entry b)
")
             (read-module-file entry-path)))

(delete-directory/files root)

(printf "tests/rt/reader-file: ok\n")
