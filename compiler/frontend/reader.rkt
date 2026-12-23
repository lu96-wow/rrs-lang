#lang racket/base

;; Mixed-language frontend reader selector.
;;
;; Splits top-level source spans, selects the rt/scheme reader by each module
;; header, and combines normalized modules.  Duplicate user module paths are
;; diagnosed; default syntax modules are deduplicated by canonical path.
;;
;; Splitting and header inspection reuse the shared datum reader
;; (`reader/datum.rkt`); this module only performs language selection and
;; default-module partitioning.

(provide read-program-string
         read-program-syntax
         read-module-file
         read-program-file
         default-module-file-paths)

(require racket/file
         racket/list
         racket/path
         racket/port
         racket/runtime-path
         "../common/api.rkt"
         "../common/diagnostics.rkt"
         "../reader/error.rkt"
         "../reader/datum.rkt"
         "../reader/module.rkt"
         (prefix-in rt- (file "../reader/rt.rkt"))
         (prefix-in scheme- (file "../reader/scheme.rkt"))
         (prefix-in sr- (file "../reader/scheme-runtime.rkt")))

(define-runtime-path lang-lib-dir "../../lang-lib")
(define default-module-file-paths
  (list (build-path lang-lib-dir "rt-default-syntax.rt")
        (build-path lang-lib-dir "scheme-default-syntax.scm")))

(define (selector-fail name start end msg)
  (raise-reader-error msg (srcloc name start end)))

(define (module-path-key-of m)
  (module-path-key (module-form-path m)))

;; ---------------------------------------------------------------------------
;; language detection (shared datum reader)

(define (language-symbol x)
  (and (memq x '(rt scheme scheme-runtime)) x))

(define (leading-language d)
  (and (identifier? d) (language-symbol (stx-e d))))

(define (module-header-language d)
  (define els (syntax-list-elements d))
  (and els
       (>= (length els) 4)
       (identifier? (car els))
       (eq? (stx-e (car els)) 'module)
       (identifier? (caddr els))
       (language-symbol (stx-e (caddr els)))))

(define (datum-language d)
  (or (leading-language d)
      (module-header-language d)))

(define (source-language str name start end)
  (define d (read-leading-datum str name))
  (or (datum-language d)
      (selector-fail name start end
                     "cannot determine reader language from source header")))

(define (leading-shorthand s name)
  (define d (read-leading-datum s name))
  (leading-language d))

(define (detect-module-language chunk name [start-offset 0])
  (define d (read-leading-datum chunk name start-offset))
  (module-header-language d))

(define (detect-source-language str name)
  (source-language str name 0 (min 1 (string-length str))))

(define (absolute-file-path path)
  (define p (if (path? path) path (string->path path)))
  (simplify-path (path->complete-path p) #f))

(define (file-language path)
  (define abs (absolute-file-path path))
  (detect-source-language (file->string abs) (path->string abs)))

;; ---------------------------------------------------------------------------
;; default module partitioning + backend dispatch

(define (defaults-by-language paths)
  (define rt-rev '())
  (define scheme-rev '())
  (for ([p (in-list paths)])
    (case (file-language p)
      [(rt) (set! rt-rev (cons p rt-rev))]
      [(scheme) (set! scheme-rev (cons p scheme-rev))]
      [(scheme-runtime) (void)]))
  (hash 'rt (reverse rt-rev) 'scheme (reverse scheme-rev)
        'scheme-runtime '()))

(define (reader-read-program-string lang str name module-path defaults
                                    [start-offset 0])
  (case lang
    [(rt) (rt-read-program-string str name
                                  #:module-path module-path
                                  #:default-paths defaults
                                  #:start-offset start-offset)]
    [(scheme) (scheme-read-program-string str name
                                          #:module-path module-path
                                          #:default-paths defaults
                                          #:start-offset start-offset)]
    [(scheme-runtime) (sr-read-program-string str name
                                              #:module-path module-path
                                              #:start-offset start-offset)]
    [else (selector-fail name 0 0 (format "unknown reader language: ~a" lang))]))

(define (reader-read-module-file lang abs defaults)
  (case lang
    [(rt) (rt-read-module-file abs #:default-paths defaults)]
    [(scheme) (scheme-read-module-file abs #:default-paths defaults)]
    [(scheme-runtime) (sr-read-module-file abs)]
    [else (selector-fail (path->string abs) 0 0
                         (format "unknown reader language: ~a" lang))]))

(define (raise-duplicate-module! fallback-name m)
  (define loc (stx-srcloc m))
  (define src (and loc (srcloc-source loc)))
  (selector-fail (or src fallback-name)
                 (if loc (srcloc-start loc) 0)
                 (if loc (srcloc-end loc) 0)
                 (format "duplicate module path: ~a"
                         (module-path->datum (module-form-path m)))))

;; ---------------------------------------------------------------------------
;; public selector API

(define (read-program-string str [name '<mixed>]
                             #:module-path [module-path #f]
                             #:default-paths [default-paths default-module-file-paths])
  (define defaults (defaults-by-language default-paths))
  (define sh (leading-shorthand str name))
  (cond
    [sh
     (reader-read-program-string sh str name module-path
                                 (hash-ref defaults sh '()))]
    [else
     (define spans (source-datum-spans str name))
     (define default-forms (make-hash))
     (define default-order-rev '())
     (define overridden-defaults (make-hash))
     (define user-seen (make-hash))
     (define users-rev '())
     (for ([span (in-list spans)])
       (define start (car span))
       (define end (cdr span))
       (define chunk (substring str start end))
       (define lang
         (or (detect-module-language chunk name start)
             (selector-fail name start end
                            "cannot determine reader language from module header")))
       ;; Pass the chunk start offset instead of building a padded string.
       (define forms
         (reader-read-program-string lang chunk name module-path
                                     (hash-ref defaults lang '())
                                     start))
       (unless (pair? forms)
         (selector-fail name start end "module reader produced no forms"))
       (define user (last forms))
       (define chunk-defaults (drop-right forms 1))
       (for ([d (in-list chunk-defaults)])
         (define k (module-path-key-of d))
         (unless (hash-has-key? default-forms k)
           (hash-set! default-forms k d)
           (set! default-order-rev (cons k default-order-rev))))
       (define uk (module-path-key-of user))
       (when (hash-has-key? user-seen uk)
         (raise-duplicate-module! name user))
       (hash-set! user-seen uk #t)
       (when (hash-has-key? default-forms uk)
         (hash-set! overridden-defaults uk #t))
       (set! users-rev (cons user users-rev)))
     (define defaults-out
       (for/list ([k (in-list (reverse default-order-rev))]
                  #:unless (hash-has-key? overridden-defaults k))
         (hash-ref default-forms k)))
     (append defaults-out (reverse users-rev))]))

(define (read-program-syntax in [name '<mixed>]
                             #:module-path [module-path #f]
                             #:default-paths [default-paths default-module-file-paths])
  (read-program-string (port->string in) name
                       #:module-path module-path
                       #:default-paths default-paths))

(define (read-module-file path
                          #:default-paths [default-paths default-module-file-paths])
  (define abs (absolute-file-path path))
  (define defaults (defaults-by-language default-paths))
  (define lang (file-language abs))
  (reader-read-module-file lang abs (hash-ref defaults lang '())))

(define (read-program-file path
                           #:default-paths [default-paths default-module-file-paths])
  (define defaults (defaults-by-language default-paths))
  (define file-cache (make-hash))
  (define (read-file-entry abs)
    (hash-ref!
     file-cache abs
     (lambda ()
       (define lang (file-language abs))
       (define-values (stx deps entry)
         (reader-read-module-file lang abs (hash-ref defaults lang '())))
       (list stx deps entry))))
  (define default-file-map
    (for/hash ([p (in-list default-paths)])
      (define abs (absolute-file-path p))
      (define entry (read-file-entry abs))
      (values (module-path-key-of (car entry)) abs)))
  (define (dep-file dep current-abs)
    (cond
      [(hash-ref default-file-map (module-path-key dep) #f)]
      [(module-path-absolute? dep) (module-path->file-path dep)]
      [else (build-path (path-only current-abs) (module-path->file-path dep))]))
  (define seen (make-hash))
  (define modules-rev '())
  (define root-entry #f)
  (define (visit file root?)
    (define abs (absolute-file-path file))
    (cond
      [(eq? (hash-ref seen abs #f) 'visiting)
       (selector-fail (path->string abs) 0 0
                      (format "module dependency cycle involving ~a"
                              (path->string abs)))]
      [(hash-has-key? seen abs) (void)]
      [else
       (hash-set! seen abs 'visiting)
       (define entry (read-file-entry abs))
       (define stx (car entry))
       (define deps (cadr entry))
       (define entry-mod (caddr entry))
       (when root? (set! root-entry entry-mod))
       (for ([dep (in-list deps)])
         (visit (dep-file dep abs) #f))
       (hash-set! seen abs 'done)
       (set! modules-rev (cons stx modules-rev))]))
  (visit path #t)
  (values (reverse modules-rev) root-entry))
