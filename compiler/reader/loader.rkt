#lang racket/base

;; Policy-driven string/file/program loading and dependency traversal.

(provide read-program-string
         read-program-syntax
         read-module-file
         read-program-file)

(require racket/list
         racket/path
         racket/port
         "../common/api.rkt"
         "../common/diagnostics.rkt"
         "policy.rkt"
         "datum.rkt"
         "module.rkt"
         "error.rkt")

(define (unique-paths paths)
  (define seen (make-hash))
  (for/list ([p (in-list paths)]
             #:unless (let ([k (module-path-key p)])
                        (if (hash-has-key? seen k)
                            #t
                            (begin (hash-set! seen k #t) #f))))
    p))

(define (module-path-keys modules)
  (for/list ([m (in-list modules)]
             #:when (module-form? m))
    (module-path-key (module-form-path m))))

(define (read-program-syntax in policy [name '<program>]
                             #:module-path [module-path #f]
                             #:default-paths [default-paths '()]
                             #:start-offset [start-offset 0])
  (define forms (read-datum-forms in name policy #:start-offset start-offset))
  (define infos (load-default-module-infos policy default-paths))
  (define-values (modules _deps)
    (normalize-program-forms forms name module-path infos policy))
  (define user-keys (module-path-keys modules))
  (define default-modules
    (for/list ([info (in-list infos)]
               #:unless (member (module-path-key (default-module-info-path info))
                                user-keys))
      (default-module-info-stx info)))
  (append default-modules modules))

(define (read-program-string str policy [name '<program>]
                             #:module-path [module-path #f]
                             #:default-paths [default-paths '()]
                             #:start-offset [start-offset 0])
  (read-program-syntax (open-input-string str)
                       policy
                       name
                       #:module-path module-path
                       #:default-paths default-paths
                       #:start-offset start-offset))

(define (read-module-file* abs infos policy)
  (define name (path->string abs))
  (define forms
    (call-with-input-file abs
      (lambda (in) (read-datum-forms in name policy))))
  (define-values (modules source-deps)
    (normalize-program-forms forms name (file-path->module-path abs) infos policy))
  (unless (and (= (length modules) 1) (module-form? (car modules)))
    (raise-reader-error "file must contain exactly one module"
                        (srcloc name 0 0)))
  (define module-stx (car modules))
  (define default-files (map default-module-info-file infos))
  (define default-mpaths (map default-module-info-path infos))
  ;; Injected default-syntax requires are normalized with the user module's
  ;; source-dir and can acquire a source-relative absolute path; strip those
  ;; duplicates so the default-mpaths entry below is the one followed.
  (define (default-path-derived? dep)
    (for/or ([mp (in-list default-mpaths)])
      (define dc (module-path-components dep))
      (define mc (module-path-components mp))
      (and (>= (length dc) (length mc))
           (equal? (take-right dc (length mc)) mc))))
  (define filtered-source-deps
    (filter (lambda (d) (not (default-path-derived? d))) source-deps))
  (define deps
    (if (member abs default-files)
        filtered-source-deps
        (unique-paths (append default-mpaths filtered-source-deps))))
  (values module-stx deps (module-form-path module-stx)))

(define (read-module-file path policy
                          #:default-paths [default-paths '()])
  (define abs (absolute-file-path path))
  (read-module-file* abs (load-default-module-infos policy default-paths) policy))

(define (read-program-file path policy
                           #:default-paths [default-paths '()])
  (define infos (load-default-module-infos policy default-paths))
  (define default-file-map
    (for/hash ([info (in-list infos)])
      (values (module-path-key (default-module-info-path info))
              (default-module-info-file info))))
  (define (dep-file dep current-abs)
    (cond
      [(hash-ref default-file-map (module-path-key dep) #f)]
      [(module-path-absolute? dep) (module-path->file-path dep)]
      [else
       (build-path (path-only current-abs) (module-path->file-path dep))]))
  (define state (make-hash))
  (define modules-rev '())
  (define root-entry #f)
  (define (visit file root?)
    (define abs (absolute-file-path file))
    (cond
      [(eq? (hash-ref state abs #f) 'visiting)
       (raise-reader-error
        (format "module dependency cycle involving ~a" (path->string abs))
        (srcloc (path->string abs) 0 0))]
      [(eq? (hash-ref state abs #f) 'done) (void)]
      [else
       (hash-set! state abs 'visiting)
       (define-values (module-stx deps entry-path)
         (read-module-file* abs infos policy))
       (when root? (set! root-entry entry-path))
       (for ([dep (in-list deps)])
         (visit (dep-file dep abs) #f))
       (hash-set! state abs 'done)
       (set! modules-rev (cons module-stx modules-rev))]))
  (visit path #t)
  (values (reverse modules-rev) root-entry))
