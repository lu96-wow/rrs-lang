#lang racket/base

;; Scheme language reader policy facade.
;;
;; Reuses the shared tokenizer/datum reader and loader from lang/rt/reader,
;; enabling quote/quasiquote and the `scheme` shorthand language tag.  The
;; default syntax module is a normal scheme module in lang-lib/.

(provide read-program-string
         read-program-syntax
         read-module-file
         read-program-file
         file-path->module-path
         module-path->file-path
         default-module-file-paths
         entry-module? entry-module entry-module-path)

(require racket/runtime-path
         racket/path
         "../../common/api.rkt"
         "../../common/protocol-path.rkt"
         (prefix-in rt: "../rt/reader/loader.rkt")
         "../rt/reader/module.rkt"
         "../rt/reader/datum.rkt")

(define-runtime-path lang-lib-dir "../../../lang-lib")
(define default-module-file-paths
  (list (build-path lang-lib-dir "scheme-default-syntax.scm")))

(define (with-scheme-reader thunk)
  (parameterize ([current-reader-language 'scheme]
                 [current-reader-allow-quote? #t])
    (thunk)))

(define (read-program-syntax in [name '<scheme>]
                             #:module-path [module-path #f])
  (with-scheme-reader
   (lambda ()
     (rt:read-program-syntax in name
                             #:module-path module-path
                             #:default-module-paths default-module-file-paths))))

(define (read-program-string str [name '<scheme>]
                             #:module-path [module-path #f])
  (with-scheme-reader
   (lambda ()
     (rt:read-program-string str name
                             #:module-path module-path
                             #:default-module-paths default-module-file-paths))))

(define (read-module-file path)
  (with-scheme-reader
   (lambda ()
     (rt:read-module-file path
                          #:default-module-paths default-module-file-paths))))

(define (read-program-file path)
  (with-scheme-reader
   (lambda ()
     (rt:read-program-file path
                           #:default-module-paths default-module-file-paths))))
