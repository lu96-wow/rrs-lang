#lang racket/base

;; Independent scheme language reader entry point (shared parser, scheme policy).

(provide read-program-string
         read-program-syntax
         read-module-file
         read-program-file
         default-module-file-paths)

(require racket/runtime-path
         "../../compiler/common/api.rkt"
         "policy.rkt"
         (prefix-in loader: "../../compiler/reader/loader.rkt"))

(define-runtime-path lang-lib-dir "../lang-lib")

(define default-module-file-paths
  (list (build-path lang-lib-dir "scheme-default-syntax.scm")
        (build-path lang-lib-dir "scheme-base.scm")
        (build-path lang-lib-dir "scheme-control.scm")))


(define (read-program-string str [name '<scheme>]
                             #:module-path [module-path #f]
                             #:default-paths [default-paths default-module-file-paths]
                             #:start-offset [start-offset 0])
  (loader:read-program-string str scheme-policy name
                              #:module-path module-path
                              #:default-paths default-paths
                              #:start-offset start-offset))

(define (read-program-syntax in [name '<scheme>]
                             #:module-path [module-path #f]
                             #:default-paths [default-paths default-module-file-paths]
                             #:start-offset [start-offset 0])
  (loader:read-program-syntax in scheme-policy name
                              #:module-path module-path
                              #:default-paths default-paths
                              #:start-offset start-offset))

(define (read-module-file path
                          #:default-paths [default-paths default-module-file-paths])
  (loader:read-module-file path scheme-policy
                           #:default-paths default-paths))

(define (read-program-file path
                           #:default-paths [default-paths default-module-file-paths])
  (loader:read-program-file path scheme-policy
                            #:default-paths default-paths))
