#lang racket/base

;; scheme file/string/program loading and dependency traversal.
;;
;; Independent scheme reader loader: no language-selection parameters; all
;; modules and dependencies are read with the scheme reader.

(provide read-program-string
         read-program-syntax
         read-module-file
         read-program-file)

(require racket/list
         racket/path
         racket/port
         "../../../common/api.rkt"
         "../../../common/protocol-path.rkt"
         "datum.rkt"
         "error.rkt"
         "module.rkt")

(define (read-program-syntax in [name '<scheme>]
                             #:module-path [module-path #f]
                             #:default-module-paths
                             [default-paths default-module-file-paths])
  (define forms (read-datum-forms in name))
  (define infos (load-default-module-infos default-paths))
  (define-values (modules _deps)
    (normalize-program-forms forms name module-path infos))
  (define user-module-paths
    (for/list ([m (in-list modules)]
               #:when (module-form-syntax? m))
      (module-form-path-datum m)))
  (define default-modules
    (for/list ([info (in-list infos)]
               #:unless (member (cadr info) user-module-paths))
      (caddr info)))
  (append default-modules modules))

(define (read-program-string str [name '<scheme>]
                             #:module-path [module-path #f]
                             #:default-module-paths
                             [default-paths default-module-file-paths])
  (read-program-syntax (open-input-string str)
                       name
                       #:module-path module-path
                       #:default-module-paths default-paths))

(define (read-module-file* abs infos)
  (define name (path->string abs))
  (define forms
    (call-with-input-file abs
      (lambda (in) (read-datum-forms in name))))
  (define-values (modules source-deps)
    (normalize-program-forms forms name (file-path->module-path abs) infos))
  (unless (= (length modules) 1)
    (raise-reader-error "file must contain exactly one module"
                        (srcloc name 0 0)))
  (define module-stx (car modules))
  (define default-file-abs (map car infos))
  (define default-mpaths (map cadr infos))
  (define deps
    (if (member abs default-file-abs)
        source-deps
        (remove-duplicates (append default-mpaths source-deps))))
  (values module-stx deps
          (entry-module (module-form-path-datum module-stx))))

(define (read-module-file path
                          #:default-module-paths
                          [default-paths default-module-file-paths])
  (define abs (absolute-file-path path))
  (read-module-file* abs (load-default-module-infos default-paths)))

(define (read-program-file path
                           #:default-module-paths
                           [default-paths default-module-file-paths])
  (define infos (load-default-module-infos default-paths))
  ;; Default modules are identified by their normalized module path in
  ;; dependencies; remember how to map those paths back to their source files.
  (define default-file-map
    (for/hash ([info (in-list infos)])
      (values (cadr info) (car info))))
  (define (dep-file dep)
    (hash-ref default-file-map dep (lambda () (module-path->file-path dep))))
  (define seen (make-hash))
  (define modules-rev '())
  (define root-entry-module #f)
  (define (visit file root?)
    (define abs (absolute-file-path file))
    (cond
      [(eq? (hash-ref seen abs #f) 'visiting)
       (raise-reader-error
        (format "module dependency cycle involving ~a" (path->string abs))
        (srcloc (path->string abs) 0 0))]
      [(hash-has-key? seen abs) (void)]
      [else
       (hash-set! seen abs 'visiting)
       (define-values (module-stx deps entry-mod)
         (read-module-file* abs infos))
       (when root? (set! root-entry-module entry-mod))
       (for ([dep (in-list deps)])
         (visit (dep-file dep) #f))
       (hash-set! seen abs module-stx)
       (set! modules-rev (cons module-stx modules-rev))]))
  (visit path #t)
  (values (reverse modules-rev) root-entry-module))
